; SPDX-FileCopyrightText: 2023-2026 Zeal 8-bit Computer <contact@zeal8bit.com>
;
; SPDX-License-Identifier: Apache-2.0

        INCLUDE "osconfig.asm"
        INCLUDE "errors_h.asm"
        INCLUDE "drivers_h.asm"
        INCLUDE "utils_h.asm"
        INCLUDE "interrupt_h.asm"
        INCLUDE "mmu_h.asm"
        INCLUDE "stdout_h.asm"
        INCLUDE "drivers/keyboard_h.asm"

        DEFC KB_FIFO_SIZE = 16
        DEFC KB_INTERNAL_BUFFER_SIZE = 255

        ; Raw or cooked
        DEFC KB_MODE_MASK      = 3
        ; Non-block or blocking
        DEFC KB_MODE_TYPE      = 4

        EXTERN zos_sys_reserve_page_1
        EXTERN zos_sys_restore_pages
        EXTERN zos_vfs_set_stdin

        ; Implementation dependent, can be PS/2 or parallel or I2C
        EXTERN keyboard_impl_modifiers
        EXTERN keyboard_impl_init
        EXTERN keyboard_impl_next_key
        EXTERN keyboard_impl_flags_update
        EXTERN strlen

        ; Get the number the characters in the FIFO in register A and set the flags
        MACRO KB_FIFO_SIZE
            ld a, (kb_fifo_size)
            and a                ; Update flags
        ENDM

        SECTION KERNEL_DRV_TEXT
        ; Initialize the keyboard driver. This is called only once, at boot up.
keyboard_init:
        call keyboard_impl_init
        ; Initialize the software FIFO
        ld hl, kb_fifo
        ld (kb_fifo_wr), hl
        ld (kb_fifo_rd), hl
        ld a, KB_MODE_COOKED
        ld (kb_mode), a
        ; Register the keyboard as the default stdin
        ld hl, this_struct
        call zos_vfs_set_stdin
keyboard_deinit:
keyboard_open:
        ld a, ERR_SUCCESS
        ret


keyboard_seek:
        ld a, ERR_NOT_SUPPORTED
        ret


        ; Perform an I/O requested by the user application.
        ; Parameters:
        ;       B - Dev number the I/O request is performed on.
        ;       C - Command number. Driver-dependent.
        ;       DE - 16-bit parameter, also driver-dependent.
        ; Returns:
        ;       A - ERR_SUCCESS on success, error code else
        ;       DE - Driver dependent, NOT PRESERVED
        ; Alters:
        ;       A, BC, DE, HL
keyboard_ioctl:
        ld a, c
        cp KB_CMD_SET_MODE
        jr nz, _keyboard_invalid_parameter
        ; Check if the current mode is the same as the new one
        ld hl, kb_mode
        ld a, e
        sub (hl)
        ; Same mode if 0, return (success)
        ret z
        ; Mode is different, set the new mode...
        ld (hl), e
        ; ...and clear the flags
        inc hl
        xor a
        ld (hl), a
        ; Leaving RAW discards any deferred release. Changing only the
        ; blocking flag keeps it for the next read.
        ld a, e
        and KB_MODE_MASK
        ret z
        xor a
        ld (kb_pending_release), a
        ret
_keyboard_invalid_parameter:
        ld a, ERR_INVALID_PARAMETER
        ret


        ; Calculate the minimum between HL and BC and store it in BC
keyboard_min_hl_bc:
        or a
        sbc hl, bc
        ret nc
        add hl, bc
        ld b, h
        ld c, l
        ret


        ; Write to the internal cooked buffer.
        ; Parameters:
        ;       DE - Source buffer.
        ;       BC - Size to write in bytes. Guaranteed to be equal to or smaller than 16KB.
        ;       A  - Should be DRIVER_OP_NO_OFFSET in our case (as not registered as a disk)
        ; Returns:
        ;       A  - ERR_SUCCESS if success, error code else
        ;       BC - Number of bytes read.
        ; Alters:
        ;       This function can alter any register.
keyboard_write:
        ; If the parameter is 0, return
        ld a, b
        or c
        ret z
        ld a, (kb_mode)
        and KB_MODE_MASK
        cp KB_MODE_COOKED
        jr nz, _write_bad_mode
        ; Cooked mode, copy the minimum between BC and KB_INTERNAL_BUFFER_SIZE
        ; Calculate the minimum between the string length and the given length
        push bc
        ex de, hl
        call strlen
        ex de, hl
        pop hl
        call keyboard_min_hl_bc
        ld hl, KB_INTERNAL_BUFFER_SIZE
        call keyboard_min_hl_bc
        ; Check if the size is 0 (B is 0, check C)
        ld a, c
        or a
        ret z
        push bc
        ld (kb_buffer_size), a
        ld (kb_buffer_cursor), a
        ; Copy (B)C bytes to the internal buffer
        ld hl, kb_internal_buffer
        ex de, hl
        ldir
        ; Success
        xor a
        pop bc
        ret
_write_bad_mode:
        ld a, ERR_BAD_MODE
        ret


        ; Read characters from the keyboard
        ; Parameters:
        ;       DE - Destination buffer.
        ;       BC - Size to read in bytes. Guaranteed to be equal to or smaller than 16KB.
        ;       A  - Should be DRIVER_OP_NO_OFFSET in our case (as not registered as a disk)
        ; Returns:
        ;       A  - ERR_SUCCESS if success, error code else
        ;       BC - Number of bytes read.
        ; Alters:
        ;       This function can alter any register.
keyboard_read:
        ; If the parameter is 0, return
        ld a, b
        or c
        ret z
        ld a, (kb_mode)
        and KB_MODE_MASK
        cp KB_MODE_RAW
        jp z, keyboard_read_raw
        ; Read into the internal buffer first
        push de
        push bc
        call stdout_op_start
        call keyboard_read_cooked
        call stdout_op_end
        ; Copy the internal buffer to the user buffer
        ; BC contains the size of the filled internal buffer.
        ; DE contains the address of the internal buffer to copy from.
        ; We have to copy the minimum between filled buffer and
        ; user buffer length
        pop hl
        call keyboard_min_hl_bc
        ex de, hl       ; internal buffer becomes the source
        pop de
        ; BC is set to the minimum already, push it to return it afterwards
        push bc
        ldir
        pop bc
        ; Return success
        xor a
        ret


        ; Close the keyboard instance, in our case, we will clean the FIFO
keyboard_close:
        xor a
        ret

        ;======================================================================;
        ;================= P R I V A T E   R O U T I N E S ====================;
        ;======================================================================;


        ; Read the bytes from the keyboard in the internal buffer in cooked mode.
        ; We can only return once the new line character has been pressed.
        ; Moreover, when this happens, the buffer will be printed to the screen.
        ; Parameters:
        ;       None
        ; Returns:
        ;       DE - Address of the buffer where we filled the bytes
        ;       BC - Number of bytes filled in DE
        ;          - This routine also clears the internal buffer size and cursor
        ; Alters:
        ;       A, BC, DE, HL
keyboard_read_cooked:
        ; Check if the buffer already has some data (from `write` syscall)
        ld a, (kb_buffer_size)
        or a
        jr z, _keyboard_read_ignore
        ld b, a
        ld de, kb_internal_buffer
@populate_char:
        ld a, (de)
        push bc
        call stdout_print_char
        pop bc
        inc de
        djnz @populate_char
        ; If the buffer is full, it will not be sent to the user yet
        ; because it is still be possible to go back and remove some characters.
_keyboard_read_ignore:
        ; Let's force blocking read in cooked mode
        xor a   ; Not in raw mode
        call keyboard_next_key
        or a
        jr z, _keyboard_read_ignore
        ; Check for a KB_EVT_RELEASED event
        bit KB_EVT_RELEASED_BIT, b
        jp nz, _keyboard_read_released_key
        ; The graphic driver should now take care of the cursor
  IF CONFIG_LAYOUT_USE_EXTENDED_ASCII
        ; Check if it is an extended ASCII character
        bit KB_EVT_EXT_ASCII_BIT, b
        jr nz, @print_ascii_char
  ENDIF
        ; Check that it is a printable character: from 0x20 to 0x7E
        bit 7, a
        jp nz, _keyboard_extended_char
        cp 0x20
        jp c, _keyboard_ctrl_char
@print_ascii_char:
        ; Printable character, save it and print it in B!
        ld b, a
        ; If the character received was in the base scan, we may need to convert it to
        ; an upper scan character if shift or caps lock is activated.
        ld a, (kb_flags)
        and KB_FLAG_MASK
        push de
        call nz, keyboard_impl_modifiers
        pop de
        ; Check that the size has not reached the maximum
        ld a, (kb_buffer_size)
        cp KB_INTERNAL_BUFFER_SIZE - 1    ; Keep space for the last \n
        jr z, _keyboard_read_ignore     ; Ignore this character as the line is full already
        ; Line not full, append the character to the buffer
        ld c, a                         ; c contains the size of the buffer
        ld a, (kb_buffer_cursor)
        ld e, a                         ; e contains the cursor in the buffer
        ; HL = kb_internal_buffer + command_cursor
        ld hl, kb_internal_buffer
        ADD_HL_A()
        ld a, e
        ; If the cursor is not at the end (e.g. not equal to the size),
        ; we have to shift the whole command to the right
        sub c
        ; A needs to be 0 if we jump directly to not_shift label
        jp z, _keyboard_not_shift
        add c
        push bc
        ; We have to copy from the end to the cursor
        ; So let's make DE (destination) point to the end of the buffer
        ; DE = kb_internal_buffer (HL) + size (C)
        ld hl, kb_internal_buffer
        ld b, 0
        add hl, bc
        ld d, h
        ld e, l
        ; HL points to the character right before DE
        dec hl
        ; We have to move (size - cursor) bytes
        neg
        add c
        ; Put it into BC for ldrr instruction. (B is already 0)
        ld c, a
        ; Both HL and DE will be decremented
        lddr
        ; We will have to tell the video driver to update the line
        ; Characters moved count in a.
        ld c, a
        inc c
        ; Pop character to print in A, but keep it on the stack
        pop af
        push af
        ; Save the character in the buffer!
        ld (de), a
        ; Print the rest of the buffer on the screen.
        call stdout_print_buffer
        pop af
        call stdout_print_char
        jp _keyboard_increment_size_and_cursor
_keyboard_not_shift:
        ; Save the character in the buffer!
        ld (hl), b
        ; Characters moved count in a
        ld c, a
        inc c
        ; Print the characters (b) on the screen.
        ; It's not mandatory to put the right BC and DE
        ; as these are only used in case the characters to "print"
        ; is escape character (0x1b)
        ; But we better be safe than sorry, so let's keep it for the moment
        ld a, b
        ld b, 0 ; print_buffer takes 16-bit size
        ex de, hl
        call stdout_print_char
_keyboard_increment_size_and_cursor:
        ; Now increment the size of the buffer
        ld hl, kb_buffer_size
        inc (hl)
        inc hl ; kb_buffer_cursor
        inc (hl)
        jp _keyboard_read_ignore
_keyboard_ctrl_char:
        cp '\b'
        jp z, _keyboard_ctrl_backspace
        cp '\n'
        jp z, _keyboard_ctrl_newline
        jp _keyboard_read_ignore
_keyboard_ctrl_backspace:
        ; The cursor shall not be at the beginning of the line
        ld a, (kb_buffer_cursor)
        or a
        jp z, _keyboard_read_ignore
        ; BC contains kb_buffer_size - cursor (A)
        ; HL contains &command_buffer + cursor
        ; DE contains HL - 1
        ld hl, kb_internal_buffer
        ld c, a ; Save cursor in C
        ADD_HL_A()
        ld d, h
        ld e, l
        dec de
        push de ; We will use it to update the video
        ld a, (kb_buffer_size)
        ; The total length to copy shall be incremented to avoid having
        ; BC = 0
        inc a
        sub c
        ld b, 0
        ld c, a
        push bc
        ldir
        ; As we incremented the length, HL points to the character after
        ; the last (duplicated) one. Remove this duplicate thanks to DE.
        ; Add a space to clear the duplicate character on screen, but inside
        ; the buffer, store a 0
        ld a, ' '
        dec de
        push de
        ld (de), a      ; [de] = space
        ; Decrement buffer size and cursor
        ld hl, kb_buffer_size
        dec (hl)
        inc hl ; kb_buffer_cursor
        dec (hl)
        ; Move the video cursor left
        ld a, '\b'
        call stdout_print_char
        pop hl ; End last char of buffer to replace with 0
        pop bc
        pop de
        push hl
        call stdout_print_buffer
        pop hl
        ld (hl), 0
        jp _keyboard_read_ignore
_keyboard_ctrl_newline:
        ; Add new line character to the end of the buffer
        ld hl, kb_internal_buffer
        ld a, (kb_buffer_size)
        ld b, 0
        ld c, a
        add hl, bc
        ld (hl), '\n'
        ; Reset the size and the cursor for the next iteration
        ld hl, kb_buffer_size
        ld (hl), b      ; B is zero here
        inc hl ; kb_buffer_cursor
        ld (hl), b
        ; BC is the size, increment because of '\n'
        inc c
        push bc
        ld a, '\n'
        call stdout_print_char
        pop bc
        ; Prepare the return values:
        ; DE - Address of the buffer
        ; BC - Size of the buffer, including '\n'
        ld de, kb_internal_buffer
        ret
_keyboard_extended_char:
        ; Handle the arrow keys first
        ld hl, kb_buffer_cursor
        cp KB_LEFT_ARROW
        jr z, _keyboard_extended_left_arrow
        cp KB_RIGHT_ARROW
        jr z, _keyboard_extended_right_arrow
        cp KB_UP_ARROW
        jr z, _keyboard_extended_up_arrow
        cp KB_DOWN_ARROW
        jr z, _keyboard_extended_down_arrow

        ; Handle NUMPAD_LOCK: toggle flag and update LEDs
        cp KB_NUMPAD_LOCK
        jr z, _keyboard_numlock_pressed
        ; Handle CAPS_LOCK here since it's a bit special:
        ; press toggles the flag, releasing it must not clear the flag.
        cp KB_CAPS_LOCK
        jr z, _keyboard_capslock_pressed
        ; FALL-THROUGH (for non-caps-lock extended keys)
        ; Let the release logic handle the SHIFT and ALT keys since the logic is
        ; the same, they toggle the flags
_keyboard_read_released_key:
  IF CONFIG_LAYOUT_USE_EXTENDED_ASCII
        ; Check if it is an extended ASCII character
        bit KB_EVT_EXT_ASCII_BIT, b
        jp nz, _keyboard_read_ignore
  ENDIF
        ; Check if the key released is shift. Let's ignore the edge case where
        ; both (left & right) shift keys are pressed and one only is released.
        ld l, 1 << KB_FLAG_SHIFT_BIT
        cp KB_LEFT_SHIFT
        jr z, _keyboard_extended_toggle_flag
        cp KB_RIGHT_SHIFT
        jr z, _keyboard_extended_toggle_flag

        ; Handle the ALT flag similarly
        ld l, 1 << KB_FLAG_ALT_BIT
        cp KB_LEFT_ALT
        jr z, _keyboard_extended_toggle_flag
        cp KB_RIGHT_ALT
        jp nz, _keyboard_read_ignore
        ; Fall-through
_keyboard_extended_toggle_flag:
        ; Toggle the given flag bit in L register
        ld a, l
        ld hl, kb_flags
        ; A ^= [kb_flags]
        xor (hl)
        ld (hl), a
        jp _keyboard_read_ignore
_keyboard_numlock_pressed:
        ; Toggle the num lock flag
        ld a, 1 << KB_FLAG_NUM_LOCK_BIT
        jr _keyboard_flags_update
_keyboard_capslock_pressed:
        ld a, 1 << KB_FLAG_SHIFT_BIT
_keyboard_flags_update:
        ; Toggle the shift flag (caps lock toggles shift on/off)
        ld hl, kb_flags
        xor (hl)
        ld (hl), a
        call keyboard_impl_flags_update
        jp _keyboard_read_ignore
_keyboard_extended_left_arrow:
        ; The cursor shall not be at the beginning of the line
        ld a, (hl)
        or a
        jp z, _keyboard_read_ignore
        dec (hl)
        ld a, '\b'
        call stdout_print_char
        jp _keyboard_read_ignore
_keyboard_extended_right_arrow:
        ; Shall not be at the end of the buffer
        ld a, (kb_buffer_size)
        cp (hl)
        jp z, _keyboard_read_ignore
        ; Get the cursor value and move it forward
        ld c, (hl)
        inc (hl)
        ; There is no equivalent for backspace, "space" would erase the character
        ; under the cursor. The solution is to get the character underneath and print
        ; it again.
        ld hl, kb_internal_buffer
        ld b, 0
        add hl, bc
        ld a, (hl)
        call stdout_print_char
        jp _keyboard_read_ignore
_keyboard_extended_up_arrow:
_keyboard_extended_down_arrow:
        ; Need to override the behavior when other modes than "cooked" available
        jp _keyboard_read_ignore


        ; Return whole RAW events. One-byte requests receive presses only.
        ; Parameters:
        ;       DE - Destination buffer.
        ;       BC - Size to read in bytes. Guaranteed to be equal to or smaller than 16KB.
        ;            Bigger than 0.
        ; Returns:
        ;       A  - ERR_SUCCESS if success, error code else
        ;       BC - Number of bytes read, possibly 0 in non-blocking mode
        ; Alters:
        ;       This function can alter any register.
keyboard_read_raw:
        ; C is remaining capacity (capped at 255), B counts bytes written.
        ld a, b
        or a
        jr z, @capacity_ready
        ld c, 0xff
        ld b, 0
@capacity_ready:
        ; A release deferred by the previous read precedes any FIFO input.
        ld hl, kb_pending_release
        ld a, (hl)
        ld (hl), 0
        or a
        jr nz, _keyboard_read_raw_release
_keyboard_read_raw_loop:
        push bc
        ; Set A to 1 for raw mode
        ld a, 1
        call keyboard_next_key
        ; A non-blocking read can run out of events.
        or a
        jr z, _keyboard_read_raw_no_more_keys
        bit KB_EVT_RELEASED_BIT, b
        pop bc
        jr z, _keyboard_read_raw_key
_keyboard_read_raw_release:
        ; Reserve space for both bytes before writing the marker.
        dec c
        jr z, _keyboard_read_raw_no_room
        ex de, hl
        ld (hl), KB_RELEASED
        inc hl
        ex de, hl
        inc b
_keyboard_read_raw_key:
        ld (de), a
        inc de
        inc b
        dec c
        jr z, _keyboard_read_raw_loop_end
        ; Check if we still have some bytes in the keyboard FIFO
        ld a, (kb_fifo_size)
        or a
        jr nz, _keyboard_read_raw_loop
_keyboard_read_raw_loop_end:
        ; End of the loop, either because the FIFO is now empty or because the user
        ; buffer is full.
        ; Return the size written (B) in BC
        ld c, b
        xor a
        ld b, a
        ret
_keyboard_read_raw_no_more_keys:
        pop bc
        jr _keyboard_read_raw_loop_end
_keyboard_read_raw_no_room:
        ; With no bytes written this is a one-byte request. Ignore releases
        ; and keep polling for a press, respecting the blocking mode.
        inc c
        ld h, a
        ld a, b
        or a
        jr z, _keyboard_read_raw_loop
        ; A larger read has just one byte left. Save the decoded key.
        ld a, h
        ld (kb_pending_release), a
        jr _keyboard_read_raw_loop_end


        ; Wait for the next key event (press or release)
        ; Parameters:
        ;   A - 1 if in raw mode, 0 else
        ; Returns:
        ;   A - 0 if no key available (non-blocking mode only!)
        ;       Any positive value else
        ; Alters:
        ;   A, HL, BC (DE must not be altered)
keyboard_next_key:
        ; Get a key from the implementation
        push de
        call keyboard_impl_next_key
        pop de
        or a
        ; If A is not zero, we received a char, we can return directly
        ret nz
        ; Having no next key is valid if we are in non-blocking mode
        ld a, (kb_mode)
        ; Result is zero in blocking mode
        and KB_READ_NON_BLOCK
        ; If in blocking mode (0), try again
        jr z, keyboard_next_key
        ; Non-blocking mode, we can return 0
        xor a
        ret


        ; Get the size of the Keyboard FIFO
        ; Parameters:
        ;   -
        ; Returns:
        ;   A - Size of the FIFO
        ;   Z/NZ flag - Set if A is 0
        ; Alters:
        ;   A
        PUBLIC keyboard_fifo_size
keyboard_fifo_size:
        ld a, (kb_fifo_size)
        or a
        ret


        ; Enqeue a value in the keyboard FIFO. If the FIFO is empty, A will not be 0
        ; Parameters:
        ;       A - Value to enqueue in the FIFO
        ; Returns:
        ;       -
        ; Alters:
        ;       A, HL
        PUBLIC keyboard_enqueue
keyboard_enqueue:
        ld hl, (kb_fifo_wr)
        ld (hl), a
        ; Increment HL. We know that HL is aligned on KB_FIFO_SIZE.
        ; So L can be incremented alone, but keep the upper bit like
        ; they are in the FIFO address
        inc l
        ld a, l
        ; And A with the upper bits of L that shall not change
        ; For example, when HL is aligned on 16, L upper nibble
        ; must not change, thus we should have A AND 0xNF where
        ; N = L upper nibble
        and KB_FIFO_SIZE - 1
        add kb_fifo & 0xff
        ld (kb_fifo_wr), a
        ; Check if the size needs update (i.e. FIFO not full)
        ld a, (kb_fifo_size)
        cp KB_FIFO_SIZE
        ; In case the FIFO is full, we need to push read cursor forward
        jr z, _keyboard_queue_next_read
        ; Else, simply increment the size
        inc a
        ld (kb_fifo_size), a
        ret
_keyboard_queue_next_read:
        ld a, l
        ld (kb_fifo_rd), a
        ret

        ; Dequeue a value from the FIFO. If the FIFO is empty, 0 will be returned in
        ; register A and Z flag will be set.
        ; If the FIFO is not empty, A will contain the dequeued byte and Z will not be set.
        ; Parameters:
        ;       None
        ; Returns:
        ;       A - Value dequeued, 0 if the queue was empty
        ;       Z/NZ - Set if queue was empty
        ; Alters:
        ;       A, HL
        PUBLIC keyboard_dequeue
keyboard_dequeue:
        ld hl, kb_fifo_size
        ; The following needs to be a critical section in order to prevent
        ; a size corruption.
        ; Indeed, let's say ld a, (hl), loads 5 in A; a keyboard interrupt
        ; occurs, set the size to 6, we come back to the current routine
        ; decrement A, it becomes 4, and set it in kb_fifo_size, then
        ; we would have lost a byte!
        ; Disable interrupt to prevent this to happen.
        ld a, (hl)
        or a
        ret z
_keyboard_dequeue_notempty:
        ENTER_CRITICAL()
        dec (hl)
        ; We can now read safely from the FIFO, as we have our proper
        ; pointer to read, and because we are the only reader of the FIFO
        ; no need to do this in a critical section.
        ld hl, (kb_fifo_rd)
        ld h, (hl)
        ; Increment L, the same way we did in enqueue
        inc l
        ld a, l
        and KB_FIFO_SIZE - 1
        add kb_fifo & 0xff
        ld (kb_fifo_rd), a      ; Update lowest byte
        EXIT_CRITICAL()
        ; Store the dequeued value in A
        or 1    ; MAke sure Z flag is NOT set
        ld a, h
        ret


        SECTION DRIVER_BSS
kb_fifo_wr: DEFS 2
kb_fifo_rd: DEFS 2
kb_fifo_size: DEFS 1
kb_pending_release: DEFS 1  ; Decoded RAW release key, zero if none

        ; Make sure these two always follow eachother
kb_mode:  DEFS 1    ; Lo
kb_flags: DEFS 1

kb_internal_buffer: DEFS KB_INTERNAL_BUFFER_SIZE
        ASSERT(KB_INTERNAL_BUFFER_SIZE < 256)
kb_buffer_size: DEFS 1
        ; Index of the cursor in the internal buffer
        ; 0 <= cursor <= KB_INTERNAL_BUFFER_SIZE - 1
kb_buffer_cursor: DEFS 1

        SECTION DRIVER_BSS_ALIGN16
        ALIGN 16
kb_fifo: DEFS KB_FIFO_SIZE
        ; The FIFO size must be a power of two, and be less or equal to 256
        ASSERT(KB_FIFO_SIZE != 0 && KB_FIFO_SIZE <= 256)
        ASSERT((KB_FIFO_SIZE & (KB_FIFO_SIZE - 1)) == 0)



        SECTION KERNEL_DRV_VECTORS
this_struct:
NEW_DRIVER_STRUCT("KEYB", \
                  keyboard_init, \
                  keyboard_read, keyboard_write, \
                  keyboard_open, keyboard_close, \
                  keyboard_seek, keyboard_ioctl, \
                  keyboard_deinit)
