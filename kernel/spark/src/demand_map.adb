--  SPDX-License-Identifier: GPL-3.0-or-later
--  Ver demand_map.ads.

package body Demand_Map with
  SPARK_Mode,
  Refined_State => (State => (List, Count))
is
   List  : Table := (others => (others => (Low => 0, High => 0)));
   Count : Count_Table := (others => 0);

   function Ranges return Table is (List) with
     Refined_Global => (Input => List);

   function Counts return Count_Table is (Count) with
     Refined_Global => (Input => Count);

   procedure Clear (Space : U64) with
     Refined_Global => (In_Out => Count, Proof_In => List)
   is
   begin
      if Valid_Space (Space) then
         Count (Space_Id (Space)) := 0;
      end if;
   end Clear;

   function Add (Space, Low, High : U64) return U64 with
     Refined_Global => (In_Out => (List, Count))
   is
      S : Space_Id;
      N : U64;
   begin
      if not Valid_Space (Space) or else not Range_Ok ((Low, High)) then
         return Status_Invalid;
      end if;
      S := Space_Id (Space);
      N := Count (S);
      if N >= Max_Reserves then
         return Status_Invalid;
      end if;
      for I in Slot loop
         if Used (I, N) and then not Apart (List (S) (I), (Low, High)) then
            return Status_Invalid;
         end if;
         pragma Loop_Invariant
           (for all J in Slot'First .. I =>
              (if Used (J, N) then Apart (List (S) (J), (Low, High))));
      end loop;
      List (S) (Slot (N)) := (Low, High);
      Count (S) := N + 1;
      return Status_Ok;
   end Add;

   function Find (Space, Va : U64) return U64 with
     Refined_Global => (Input => (List, Count))
   is
      S : Space_Id;
   begin
      if not Valid_Space (Space) then
         return 0;
      end if;
      S := Space_Id (Space);
      for I in Slot loop
         if Used (I, Count (S))
           and then Va >= List (S) (I).Low
           and then Va < List (S) (I).High
         then
            return 1;
         end if;
         pragma Loop_Invariant
           (for all J in Slot'First .. I =>
              not (Used (J, Count (S))
                   and then Va >= List (S) (J).Low
                   and then Va < List (S) (J).High));
      end loop;
      return 0;
   end Find;

end Demand_Map;
