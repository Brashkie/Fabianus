--  SPDX-License-Identifier: GPL-3.0-or-later
--  Páginas bajo demanda (Hito 44): qué direcciones de un espacio reciben una
--  página a cero en su primer acceso.
--
--  Al crear un proceso, el kernel reserva su pila y las páginas de datos sin
--  bytes del archivo (.bss) en vez de mapearlas. Cuando el programa lee o
--  escribe en una de ellas, el procesador falla, el kernel pregunta a Find
--  y, si la dirección está reservada, mapea un marco a cero con lectura y
--  escritura (nunca ejecución) y repite la instrucción. La dirección del
--  fallo la elige el programa: Find es lo único que la mira.
--
--  Teorema:
--    * Find contesta 1 exactamente cuando la dirección cae en una reserva
--      de ese espacio (Covered); nada fuera de ellas recibe una página.
--    * Toda reserva está alineada a página, no es vacía, cae entera en la
--      ventana de usuario y no se pisa con otra del mismo espacio
--      (Well_Formed): cada página está como mucho en una reserva.
--    * Las reservas de un espacio solo cambian con Clear y Add de ese
--      espacio: crear o acabar otro proceso no las toca.
--
--  Que Map (User_Space) dé un marco propio del espacio, y nunca sustituya
--  una página ya mapeada, lo demuestra User_Space. No es reentrante: quien
--  llama tiene el cerrojo global.

pragma Unevaluated_Use_Of_Old (Allow);

package Demand_Map with
  SPARK_Mode,
  Abstract_State    => State,
  Initializes       => State,
  Initial_Condition => Well_Formed
is
   type U64 is mod 2**64 with Size => 64;

   Max_Spaces   : constant := 4;
   --  La pila y un rango por segmento (Elf_Check.Max_Segments).
   Max_Reserves : constant := 5;
   Page_Bytes   : constant U64 := 4096;
   User_Base    : constant U64 := 2**32;
   User_Limit   : constant U64 := 2**38;

   Status_Ok      : constant U64 := 0;
   Status_Invalid : constant U64 := 1;

   type Space_Id is range 1 .. Max_Spaces;
   type Slot is range 0 .. Max_Reserves - 1;

   --  Las direcciones [Low, High).
   type Reserve is record
      Low  : U64;
      High : U64;
   end record;

   type Reserve_List is array (Slot) of Reserve;
   type Table is array (Space_Id) of Reserve_List;
   type Count_Table is array (Space_Id) of U64;

   function Valid_Space (Space : U64) return Boolean is
     (Space >= 1 and then Space <= U64 (Max_Spaces));

   function Range_Ok (R : Reserve) return Boolean is
     (R.Low < R.High
      and then R.Low mod Page_Bytes = 0
      and then R.High mod Page_Bytes = 0
      and then R.Low >= User_Base
      and then R.High <= User_Limit);

   function Apart (A, B : Reserve) return Boolean is
     (A.High <= B.Low or else B.High <= A.Low);

   function Used (I : Slot; Count : U64) return Boolean is
     (U64 (I) < Count);

   function List_Ok (L : Reserve_List; Count : U64) return Boolean is
     (Count <= Max_Reserves
      and then (for all I in Slot => (if Used (I, Count) then Range_Ok (L (I))))
      and then
        (for all I in Slot =>
           (for all J in Slot =>
              (if I /= J and then Used (I, Count) and then Used (J, Count)
               then Apart (L (I), L (J))))));

   function Covered (L : Reserve_List; Count : U64; Va : U64) return Boolean is
     (for some I in Slot =>
        Used (I, Count) and then Va >= L (I).Low and then Va < L (I).High);

   --  Las reservas de cada espacio, y cuántas hay.
   function Ranges return Table with
     Ghost,
     Global => (Input => State);

   function Counts return Count_Table with
     Ghost,
     Global => (Input => State);

   function Well_Formed return Boolean is
     (for all S in Space_Id => List_Ok (Ranges (S), Counts (S)))
   with
     Ghost,
     Global => (Input => State);

   --  Un espacio nuevo, o uno que se destruye, se queda sin reservas.
   procedure Clear (Space : U64) with
     Global        => (In_Out => State),
     Pre           => Well_Formed,
     Post          =>
       Well_Formed
       and then Ranges = Ranges'Old
       and then
         (if Valid_Space (Space)
          then Counts = (Counts'Old with delta Space_Id (Space) => 0)
          else Counts = Counts'Old),
     Export,
     Convention    => C,
     External_Name => "fb_demand_clear";

   --  Reserva [Low, High) en el espacio. Status_Invalid, sin cambiar nada,
   --  si el espacio no existe, el rango no es Range_Ok, se pisa con otra
   --  reserva suya o ya tiene Max_Reserves.
   function Add (Space, Low, High : U64) return U64 with
     Side_Effects,
     Global        => (In_Out => State),
     Pre           => Well_Formed,
     Post          =>
       Well_Formed
       and then
         (if Add'Result = Status_Ok
          then Valid_Space (Space)
            and then Range_Ok ((Low, High))
            and then Counts'Old (Space_Id (Space)) < Max_Reserves
            and then
              (for all I in Slot =>
                 (if Used (I, Counts'Old (Space_Id (Space)))
                  then Apart (Ranges'Old (Space_Id (Space)) (I), (Low, High))))
            and then
              Counts
              = (Counts'Old with delta Space_Id (Space) => Counts'Old (Space_Id (Space)) + 1)
            and then
              Ranges (Space_Id (Space)) (Slot (Counts'Old (Space_Id (Space))))
              = (Low, High)
            and then
              (for all I in Slot =>
                 (if Used (I, Counts'Old (Space_Id (Space)))
                  then Ranges (Space_Id (Space)) (I) = Ranges'Old (Space_Id (Space)) (I)))
            and then
              (for all S in Space_Id =>
                 (if S /= Space_Id (Space) then Ranges (S) = Ranges'Old (S)))
          else Add'Result = Status_Invalid
            and then Ranges = Ranges'Old
            and then Counts = Counts'Old),
     Export,
     Convention    => C,
     External_Name => "fb_demand_add";

   --  1 si Va cae en una reserva del espacio; si no, 0.
   function Find (Space, Va : U64) return U64 with
     Global        => (Input => State),
     Pre           => Well_Formed,
     Post          =>
       Find'Result in 0 | 1
       and then
         (Find'Result = 1)
         = (Valid_Space (Space)
            and then Covered (Ranges (Space_Id (Space)), Counts (Space_Id (Space)), Va)),
     Export,
     Convention    => C,
     External_Name => "fb_demand_find";

end Demand_Map;
