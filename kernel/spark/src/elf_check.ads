--  SPDX-License-Identifier: GPL-3.0-or-later
--  Comprobación de programas ELF antes de cargarlos (Hito 42).
--
--  Un proceso puede lanzar un programa leído de un archivo: lo deja en una
--  región compartida y el kernel lo carga en un espacio nuevo. El kernel
--  copia antes la primera página del archivo (la cabecera y la tabla de
--  segmentos) a memoria suya, así que nadie puede cambiarla mientras se
--  comprueba, y Check decide con esa copia qué páginas mapear y con qué
--  permisos.
--
--  Teorema (postcondición de Check): si contesta Status_Ok,
--    hay de 1 a Max_Segments segmentos, y cada uno
--      cae entero en la ventana de la imagen [Image_Base, Image_Limit),
--      sin que ninguna suma se desborde (Seg_Ok, Inside);
--      tiene sus bytes del archivo dentro del archivo (Offset + Filesz no
--      pasa de Length), y no más que su tamaño en memoria;
--      empieza en el mismo punto de su página en el archivo y en memoria,
--      así que cada página de memoria toma sus bytes de una sola página
--      del archivo;
--      se puede leer, leer y escribir, o leer y ejecutar, pero nunca
--      escribir y ejecutar (W^X);
--    dos segmentos no comparten ninguna página (Disjoint), así que mapear
--      uno nunca choca con otro;
--    la entrada está, alineada, dentro de un segmento ejecutable.
--
--  Como la ventana tiene Image_Pages páginas y los segmentos no se pisan,
--  un programa nunca ocupa más de Image_Pages marcos (más su pila).
--
--  Solo se aceptan ejecutables estáticos de RISC-V de 64 bits, little
--  endian (ET_EXEC, EM_RISCV): sin intérprete, sin enlace dinámico y sin
--  TLS. Los demás tipos de cabecera de programa (notas, atributos, la pila
--  de GNU) se ignoran.

package Elf_Check with
  SPARK_Mode
is
   type U64 is mod 2**64 with Size => 64;
   type U8 is mod 2**8 with Size => 8;

   Page_Bytes   : constant := 4096;
   --  Lo que el kernel copia: la cabecera y la tabla deben caber aquí.
   Header_Bytes : constant := 4096;
   --  Lo más largo que puede ser un archivo (Fs_Core.Max_Length).
   Max_Bytes    : constant := 65536;
   Max_Segments : constant := 4;
   Max_Headers  : constant := 16;
   Image_Pages  : constant := 64;
   Image_Base   : constant U64 := 16#1_0000_0000#;
   Image_Limit  : constant U64 := Image_Base + Image_Pages * Page_Bytes;
   Base_Page    : constant U64 := Image_Base / Page_Bytes;
   Limit_Page   : constant U64 := Image_Limit / Page_Bytes;

   --  Como FB_PERM_*.
   Perm_Read         : constant U64 := 1;
   Perm_Read_Write   : constant U64 := 2;
   Perm_Read_Execute : constant U64 := 3;

   Status_Ok      : constant U64 := 0;
   Status_Invalid : constant U64 := 1;

   type Byte_Index is range 0 .. Header_Bytes - 1;
   type Header is array (Byte_Index) of U8 with
     Convention => C;

   --  Un segmento que cargar: Memsz bytes desde Vaddr, los Filesz primeros
   --  copiados del archivo desde Offset y el resto a cero.
   type Segment is record
      Vaddr  : U64;
      Memsz  : U64;
      Offset : U64;
      Filesz : U64;
      Perm   : U64;
   end record with
     Convention => C;

   type Seg_Index is range 0 .. Max_Segments - 1;
   type Segment_Array is array (Seg_Index) of Segment with
     Convention => C;

   function Seg_Ok (S : Segment; Length : U64) return Boolean is
     (S.Vaddr >= Image_Base
      and then S.Vaddr < Image_Limit
      and then S.Memsz >= 1
      and then S.Memsz <= Image_Limit - S.Vaddr
      and then S.Filesz <= S.Memsz
      and then S.Offset <= Length
      and then S.Filesz <= Length - S.Offset
      and then S.Vaddr mod Page_Bytes = S.Offset mod Page_Bytes
      and then S.Perm in Perm_Read | Perm_Read_Write | Perm_Read_Execute);

   --  Primera y última página que toca (números de página, incluidas).
   function First_Page (S : Segment) return U64 is
     (S.Vaddr / Page_Bytes);
   function Last_Page (S : Segment) return U64 is
     ((S.Vaddr + S.Memsz - 1) / Page_Bytes);

   function Inside (S : Segment) return Boolean is
     (First_Page (S) >= Base_Page
      and then Last_Page (S) < Limit_Page
      and then First_Page (S) <= Last_Page (S));

   --  No comparten ninguna página.
   function Apart (A, B : Segment) return Boolean is
     (Last_Page (A) < First_Page (B) or else Last_Page (B) < First_Page (A));

   function Used (I : Seg_Index; Count : U64) return Boolean is
     (U64 (I) < Count);

   function Disjoint (Segs : Segment_Array; Count : U64) return Boolean is
     (for all I in Seg_Index =>
        (for all J in Seg_Index =>
           (if I /= J and then Used (I, Count) and then Used (J, Count)
            then Apart (Segs (I), Segs (J)))));

   function Start_Ok
     (Segs : Segment_Array; Count : U64; Start : U64) return Boolean
   is
     (Start mod 2 = 0
      and then
        (for some I in Seg_Index =>
           Used (I, Count)
           and then Segs (I).Perm = Perm_Read_Execute
           and then Start >= Segs (I).Vaddr
           and then Start - Segs (I).Vaddr < Segs (I).Memsz));

   function Image_Ok
     (Segs : Segment_Array; Count : U64; Start : U64; Length : U64)
      return Boolean
   is
     (Count in 1 .. Max_Segments
      and then Length <= Max_Bytes
      and then
        (for all I in Seg_Index =>
           (if Used (I, Count)
            then Seg_Ok (Segs (I), Length) and then Inside (Segs (I))))
      and then Disjoint (Segs, Count)
      and then Start_Ok (Segs, Count, Start));

   --  Comprueba un ELF de Length bytes cuya primera página (o todo él, si
   --  es más corto, con el resto a cero) es H. Si es válido deja sus
   --  segmentos cargables en Segs (los Count primeros) y la entrada en
   --  Start.
   procedure Check
     (H      : Header;
      Length : U64;
      Segs   : out Segment_Array;
      Count  : out U64;
      Start  : out U64;
      Status : out U64)
   with
     Global        => null,
     Post          =>
       Status in Status_Ok | Status_Invalid
       and then
         (if Status = Status_Ok then Image_Ok (Segs, Count, Start, Length)),
     Export,
     Convention    => C,
     External_Name => "fb_elf_check";

end Elf_Check;
