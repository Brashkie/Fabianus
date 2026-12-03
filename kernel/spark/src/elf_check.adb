--  SPDX-License-Identifier: GPL-3.0-or-later
package body Elf_Check with
  SPARK_Mode
is
   --  Tipos de cabecera de programa (p_type).
   Pt_Load    : constant U64 := 1;
   Pt_Dynamic : constant U64 := 2;
   Pt_Interp  : constant U64 := 3;
   Pt_Tls     : constant U64 := 7;

   --  Lo que dice p_flags: R = 4, W = 2, X = 1.
   Flags_Read         : constant U64 := 4;
   Flags_Read_Write   : constant U64 := 6;
   Flags_Read_Execute : constant U64 := 5;

   Elf_Header_Bytes : constant := 64;
   Entry_Bytes      : constant := 56;

   --  Enteros little endian de la cabecera.
   function Get8 (H : Header; Off : U64) return U64 is
     (U64 (H (Byte_Index (Off))))
   with Pre => Off < Header_Bytes;

   function Get16 (H : Header; Off : U64) return U64 is
     (Get8 (H, Off) + Get8 (H, Off + 1) * 2**8)
   with Pre => Off <= Header_Bytes - 2;

   function Get32 (H : Header; Off : U64) return U64 is
     (Get16 (H, Off) + Get16 (H, Off + 2) * 2**16)
   with Pre => Off <= Header_Bytes - 4;

   function Get64 (H : Header; Off : U64) return U64 is
     (Get32 (H, Off) + Get32 (H, Off + 4) * 2**32)
   with Pre => Off <= Header_Bytes - 8;

   procedure Check
     (H      : Header;
      Length : U64;
      Segs   : out Segment_Array;
      Count  : out U64;
      Start  : out U64;
      Status : out U64)
   is
      Phoff : U64;
      Phnum : U64;
      Base  : U64;
      Kind  : U64;
      Flags : U64;
      Perm  : U64;
      S     : Segment;
   begin
      Segs := (others => (others => 0));
      Count := 0;
      Start := 0;
      Status := Status_Invalid;

      if Length < Elf_Header_Bytes or else Length > Max_Bytes then
         return;
      end if;

      --  \x7fELF, 64 bits, little endian, versión 1.
      if Get32 (H, 0) /= 16#464C_457F#
        or else Get8 (H, 4) /= 2
        or else Get8 (H, 5) /= 1
        or else Get8 (H, 6) /= 1
      then
         return;
      end if;

      --  Ejecutable (ET_EXEC) de RISC-V (EM_RISCV), versión 1, con
      --  cabeceras de programa de 64 bits.
      if Get16 (H, 16) /= 2
        or else Get16 (H, 18) /= 243
        or else Get32 (H, 20) /= 1
        or else Get16 (H, 54) /= Entry_Bytes
      then
         return;
      end if;

      Phoff := Get64 (H, 32);
      Phnum := Get16 (H, 56);
      if Phnum not in 1 .. Max_Headers
        or else Phoff > Header_Bytes
        or else Phnum * Entry_Bytes > Header_Bytes - Phoff
        or else Phoff + Phnum * Entry_Bytes > Length
      then
         return;
      end if;
      Start := Get64 (H, 24);

      for P in U64 range 0 .. Phnum - 1 loop
         pragma Loop_Invariant (Count <= Max_Segments);
         pragma Loop_Invariant
           (for all I in Seg_Index =>
              (if Used (I, Count)
               then Seg_Ok (Segs (I), Length) and then Inside (Segs (I))));
         pragma Loop_Invariant (Disjoint (Segs, Count));
         pragma Loop_Invariant (Status = Status_Invalid);

         Base := Phoff + P * Entry_Bytes;
         pragma Assert (Base <= Header_Bytes - Entry_Bytes);
         Kind := Get32 (H, Base);

         if Kind = Pt_Dynamic or else Kind = Pt_Interp or else Kind = Pt_Tls
         then
            return;
         end if;

         if Kind = Pt_Load then
            Flags := Get32 (H, Base + 4);
            if Flags = Flags_Read then
               Perm := Perm_Read;
            elsif Flags = Flags_Read_Write then
               Perm := Perm_Read_Write;
            elsif Flags = Flags_Read_Execute then
               Perm := Perm_Read_Execute;
            else
               return;
            end if;

            S :=
              (Vaddr  => Get64 (H, Base + 16),
               Memsz  => Get64 (H, Base + 40),
               Offset => Get64 (H, Base + 8),
               Filesz => Get64 (H, Base + 32),
               Perm   => Perm);
            if Count = Max_Segments or else not Seg_Ok (S, Length) then
               return;
            end if;

            for I in Seg_Index loop
               if Used (I, Count) and then not Apart (Segs (I), S) then
                  return;
               end if;
               pragma Loop_Invariant
                 (for all J in Seg_Index'First .. I =>
                    (if Used (J, Count) then Apart (Segs (J), S)));
            end loop;

            Segs (Seg_Index (Count)) := S;
            Count := Count + 1;
         end if;
      end loop;

      if Count = 0 or else Start mod 2 /= 0 then
         return;
      end if;

      for I in Seg_Index loop
         if Used (I, Count)
           and then Segs (I).Perm = Perm_Read_Execute
           and then Start >= Segs (I).Vaddr
           and then Start - Segs (I).Vaddr < Segs (I).Memsz
         then
            Status := Status_Ok;
            return;
         end if;
      end loop;
   end Check;

end Elf_Check;
