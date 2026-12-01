--  SPDX-License-Identifier: GPL-3.0-or-later
package body Cap_Core with
  SPARK_Mode,
  Refined_State => (State => (Store, Counter))
is
   Empty : constant Cap :=
     (Kind => None, Object => 0, Send => False, Recv => False, Grant => False,
      Badge => 0);

   Store : Cap_Store := (others => (others => (None, 0, False, False, False, 0)));

   --  La marca que dará el próximo Mint (Hito 41). Solo sube.
   Counter : U64 := Minted_First;

   function Snapshot return Cap_Store is (Store);

   function Next_Snapshot return U64 is (Counter);

   function Valid_Rights (Rights : U64) return Boolean is (Rights <= 7);

   procedure Lemma_Witness (B : Cap_Store; C : Cap; P : Proc_Id; S : Slot_Id) with
     Ghost,
     Global => null,
     Pre    => Subsumes (B (P) (S), C),
     Post   => Is_Covered (C, B)
   is
   begin
      null;
   end Lemma_Witness;

   procedure Lemma_Badges_Kept (After, Before : Cap_Store) is
   begin
      for P in Proc_Id loop
         for S in Slot_Id loop
            pragma Assert (Is_Covered (After (P) (S), Before));
            pragma Loop_Invariant
              (for all T in Slot_Id =>
                 (if T <= S and then After (P) (T).Kind /= None
                  then Badge_Known (After (P) (T).Badge, Before)));
         end loop;
         pragma Loop_Invariant
           (for all R in Proc_Id =>
              (if R <= P
               then (for all T in Slot_Id =>
                       (if After (R) (T).Kind /= None
                        then Badge_Known (After (R) (T).Badge, Before)))));
      end loop;
   end Lemma_Badges_Kept;

   --  A solo difiere de B en una entrada, vacía o derivada de B (Q) (W).
   procedure Lemma_One_Copy
     (A, B : Cap_Store;
      P0   : Proc_Id;
      S0   : Slot_Id;
      Q    : Proc_Id;
      W    : Slot_Id)
   with
     Ghost,
     Global => null,
     Pre    =>
       (for all P in Proc_Id =>
          (for all S in Slot_Id =>
             (if P /= P0 or else S /= S0 then A (P) (S) = B (P) (S))))
       and then (A (P0) (S0).Kind = None or else Subsumes (B (Q) (W), A (P0) (S0))),
     Post   => Covered (A, B)
   is
   begin
      for P in Proc_Id loop
         for S in Slot_Id loop
            if A (P) (S).Kind /= None then
               if P = P0 and then S = S0 then
                  Lemma_Witness (B, A (P) (S), Q, W);
               else
                  Lemma_Witness (B, A (P) (S), P, S);
               end if;
            end if;
            pragma Loop_Invariant
              (for all T in Slot_Id => (if T <= S then Is_Covered (A (P) (T), B)));
         end loop;
         pragma Loop_Invariant
           (for all R in Proc_Id =>
              (if R <= P
               then (for all T in Slot_Id => Is_Covered (A (R) (T), B))));
      end loop;
   end Lemma_One_Copy;

   --  A solo difiere de B en entradas que han quedado vacías.
   procedure Lemma_Only_Removed (A, B : Cap_Store) with
     Ghost,
     Global => null,
     Pre    =>
       (for all P in Proc_Id =>
          (for all S in Slot_Id => A (P) (S) = B (P) (S) or else A (P) (S).Kind = None)),
     Post   => Covered (A, B)
   is
   begin
      for P in Proc_Id loop
         for S in Slot_Id loop
            if A (P) (S).Kind /= None then
               Lemma_Witness (B, A (P) (S), P, S);
            end if;
            pragma Loop_Invariant
              (for all T in Slot_Id => (if T <= S then Is_Covered (A (P) (T), B)));
         end loop;
         pragma Loop_Invariant
           (for all R in Proc_Id =>
              (if R <= P
               then (for all T in Slot_Id => Is_Covered (A (R) (T), B))));
      end loop;
   end Lemma_Only_Removed;

   --  Sin cambios: la autoridad queda como estaba.
   procedure Lemma_Unchanged (B : Cap_Store) with
     Ghost,
     Global => null,
     Post   => Covered (B, B)
   is
   begin
      Lemma_Only_Removed (B, B);
   end Lemma_Unchanged;

   --  Una capability que mantiene viva la marca.
   procedure Lemma_Witness_Live
     (S : Cap_Store; Object : Object_Id; Badge : U64; P : out Proc_Id; T : out Slot_Id)
   with
     Ghost,
     Global => null,
     Pre    => Badge_Live (S, Object, Badge),
     Post   => Badged_To (S (P) (T), Object, Badge)
   is
   begin
      for Q in Proc_Id loop
         for U in Slot_Id loop
            if Badged_To (S (Q) (U), Object, Badge) then
               P := Q;
               T := U;
               return;
            end if;
            pragma Loop_Invariant
              (for all V in Slot_Id'First .. U => not Badged_To (S (Q) (V), Object, Badge));
         end loop;
         pragma Loop_Invariant
           (for all R in Proc_Id'First .. Q =>
              (for all V in Slot_Id => not Badged_To (S (R) (V), Object, Badge)));
      end loop;
      --  No se llega: Pre dice que hay una.
      P := Proc_Id'First;
      T := Slot_Id'First;
   end Lemma_Witness_Live;

   procedure Lemma_Step_Notice
     (After, Before : Cap_Store;
      P             : Proc_Id;
      S             : Slot_Id;
      Notice        : U64;
      Object        : Object_Id;
      Badge         : U64)
   is
      Q : Proc_Id;
      T : Slot_Id;
   begin
      Lemma_Witness_Live (Before, Object, Badge, Q, T);
      --  Esa capability ya no está en After.
      pragma Assert (not Badged_To (After (Q) (T), Object, Badge));
      if Adds_Only (After, Before) then
         --  Un paso que solo añade la habría conservado.
         pragma Assert (After (Q) (T) = Before (Q) (T));
      else
         pragma Assert (Removes_One (After, Before, P, S, Notice));
         --  Lo único que cambió es (P, S): era ella, y era la última.
         pragma Assert (Q = P and then T = S);
         pragma Assert (Dies (Before, After, P, S));
      end if;
   end Lemma_Step_Notice;

   procedure Lemma_No_Lost_Notice
     (H      : Store_History;
      W      : Place_List;
      N      : Notice_List;
      Object : Object_Id;
      Badge  : U64)
   is
   begin
      for K in H'First .. H'Last - 1 loop
         pragma Loop_Invariant (Badge_Live (H (K), Object, Badge));
         if not Badge_Live (H (K + 1), Object, Badge) then
            Lemma_Step_Notice
              (H (K + 1), H (K), W (K).Proc, W (K).Slot, N (K), Object, Badge);
            pragma Assert (N (K) = U64 (Object));
            return;
         end if;
      end loop;
      --  Si ningún paso la mató, sigue viva al final: no se llega aquí.
      pragma Assert (H'First = H'Last);
   end Lemma_No_Lost_Notice;

   --  A solo difiere de B en (P, S), y esa entrada lleva una marca menor
   --  que NA si B cumplía Badges_Below: A también lo cumple con NA.
   procedure Lemma_Set_Below
     (A, B   : Cap_Store;
      P      : Proc_Id;
      S      : Slot_Id;
      NA, NB : U64)
   with
     Ghost,
     Global => null,
     Pre    =>
       Changes_Only (A, B, P, S)
       and then NB <= NA
       and then (if Badges_Below (B, NB) then A (P) (S).Badge < NA),
     Post   => Fresh_Kept (A, B, NA, NB)
   is
   begin
      if Badges_Below (B, NB) then
         for Q in Proc_Id loop
            for T in Slot_Id loop
               pragma Loop_Invariant
                 (for all U in Slot_Id'First .. T => A (Q) (U).Badge < NA);
            end loop;
            pragma Loop_Invariant
              (for all R in Proc_Id'First .. Q =>
                 (for all U in Slot_Id => A (R) (U).Badge < NA));
         end loop;
      end if;
   end Lemma_Set_Below;

   --  Si todas las marcas están por debajo de Next, B (con Next <= B) no
   --  la lleva nadie.
   procedure Lemma_Below_Unknown (S : Cap_Store; Next, B : U64) with
     Ghost,
     Global => null,
     Pre    => Badges_Below (S, Next) and then Next <= B,
     Post   => not Badge_Known (B, S)
   is
   begin
      null;
   end Lemma_Below_Unknown;

   procedure Lemma_Never_Reused (H : Store_History; X : Next_List; K : Natural) is
   begin
      --  El contador nunca baja y Badges_Below se mantiene paso a paso.
      for I in H'First .. K loop
         if I > H'First then
            pragma Assert (Fresh_Kept (H (I), H (I - 1), X (I), X (I - 1)));
         end if;
         pragma Loop_Invariant
           (for all J in H'First .. I =>
              Badges_Below (H (J), X (J)) and then X (J) <= X (I));
      end loop;
      for J in H'First .. K loop
         Lemma_Below_Unknown (H (J), X (J), X (K));
         pragma Loop_Invariant
           (for all L in H'First .. J => not Badge_Known (X (K), H (L)));
      end loop;
   end Lemma_Never_Reused;

   function Grant
     (Proc, Slot, Kind, Object, Rights : U64) return U64
   is
      Result : U64;
   begin
      Result := Grant_Badged (Proc, Slot, Kind, Object, Rights, 0);
      return Result;
   end Grant;

   function Grant_Badged
     (Proc, Slot, Kind, Object, Rights, Badge : U64) return U64
   is
      Old : constant Cap_Store := Store with Ghost;
   begin
      if not Valid_Proc (Proc)
        or else not Valid_Slot (Slot)
        or else not Valid_Kind (Kind)
        or else Object >= U64 (Max_Objects)
        or else not Valid_Rights (Rights)
        or else Badge >= Minted_First
      then
         return Status_Invalid;
      end if;

      if Store (Proc_Id (Proc)) (Slot_Id (Slot)).Kind /= None then
         return Status_Occupied;
      end if;

      Store (Proc_Id (Proc)) (Slot_Id (Slot)) :=
        (Kind   => Decode_Kind (Kind),
         Object => Object_Id (Object),
         Send   => (Rights and Right_Send) /= 0,
         Recv   => (Rights and Right_Recv) /= 0,
         Grant  => (Rights and Right_Grant) /= 0,
         Badge  => Badge);
      Lemma_Set_Below (Store, Old, Proc_Id (Proc), Slot_Id (Slot), Counter, Counter);
      return Status_Ok;
   end Grant_Badged;

   function Badge_Of (Proc, Slot : U64) return U64 is
   begin
      if not Valid_Proc (Proc) or else not Valid_Slot (Slot) then
         return 0;
      end if;
      return Store (Proc_Id (Proc)) (Slot_Id (Slot)).Badge;
   end Badge_Of;

   function Refers (Kind, Object : U64) return U64 is
   begin
      if not Valid_Kind (Kind) or else Object >= U64 (Max_Objects) then
         return 0;
      end if;
      for P in Proc_Id loop
         for S in Slot_Id loop
            if Store (P) (S).Kind = Decode_Kind (Kind)
              and then U64 (Store (P) (S).Object) = Object
            then
               return 1;
            end if;
            pragma Loop_Invariant
              (for all T in Slot_Id'First .. S =>
                 not (Store (P) (T).Kind = Decode_Kind (Kind)
                      and then U64 (Store (P) (T).Object) = Object));
         end loop;
         pragma Loop_Invariant
           (for all Q in Proc_Id'First .. P =>
              (for all T in Slot_Id =>
                 not (Store (Q) (T).Kind = Decode_Kind (Kind)
                      and then U64 (Store (Q) (T).Object) = Object)));
      end loop;
      return 0;
   end Refers;

   function Check (Proc, Slot, Kind, Right : U64) return U64 is
   begin
      if not Valid_Proc (Proc)
        or else not Valid_Slot (Slot)
        or else not Valid_Kind (Kind)
      then
         return No_Object;
      end if;

      declare
         C : constant Cap := Store (Proc_Id (Proc)) (Slot_Id (Slot));
      begin
         if C.Kind /= Decode_Kind (Kind) or else not Has_Right (C, Right) then
            return No_Object;
         end if;
         return U64 (C.Object);
      end;
   end Check;

   function Holds_Receive (Proc, Object : U64) return U64 is
   begin
      if not Valid_Proc (Proc) then
         return 0;
      end if;

      for S in Slot_Id loop
         if Can_Receive (Store (Proc_Id (Proc)) (S), Object) then
            return 1;
         end if;
      end loop;
      return 0;
   end Holds_Receive;

   function Other_Receiver (Proc, Object : U64) return U64 is
   begin
      if not Valid_Proc (Proc) then
         return 1;
      end if;

      for Q in Proc_Id loop
         pragma Loop_Invariant
           (for all P in Proc_Id =>
              (if P < Q and then P /= Proc_Id (Proc)
               then (for all S in Slot_Id => not Can_Receive (Store (P) (S), Object))));

         if Q /= Proc_Id (Proc) then
            for S in Slot_Id loop
               pragma Loop_Invariant
                 (for all X in Slot_Id =>
                    (if X < S then not Can_Receive (Store (Q) (X), Object)));

               if Can_Receive (Store (Q) (S), Object) then
                  return 1;
               end if;
            end loop;
         end if;
      end loop;
      return 0;
   end Other_Receiver;

   function Held (Proc, Slot : U64) return U64 is
   begin
      if not Valid_Proc (Proc) or else not Valid_Slot (Slot) then
         return 0;
      end if;
      return (if Store (Proc_Id (Proc)) (Slot_Id (Slot)).Kind = None then 0 else 1);
   end Held;

   function Derive (Proc, Src, Dst, Rights : U64) return U64 is
      Old : constant Cap_Store := Store with Ghost;
   begin
      Lemma_Unchanged (Old);

      if not Valid_Proc (Proc)
        or else not Valid_Slot (Src)
        or else not Valid_Slot (Dst)
        or else not Valid_Rights (Rights)
      then
         return Status_Invalid;
      end if;

      declare
         P      : constant Proc_Id := Proc_Id (Proc);
         From   : constant Cap := Store (P) (Slot_Id (Src));
         Copy   : constant Cap :=
           (Kind   => From.Kind,
            Object => From.Object,
            Send   => (Rights and Right_Send) /= 0,
            Recv   => (Rights and Right_Recv) /= 0,
            Grant  => (Rights and Right_Grant) /= 0,
            Badge  => From.Badge);
      begin
         if From.Kind = None
           or else (Copy.Send and then not From.Send)
           or else (Copy.Recv and then not From.Recv)
           or else (Copy.Grant and then not From.Grant)
         then
            return Status_Denied;
         end if;

         if Store (P) (Slot_Id (Dst)).Kind /= None then
            return Status_Occupied;
         end if;

         Store (P) (Slot_Id (Dst)) := Copy;
         Lemma_One_Copy (Store, Old, P, Slot_Id (Dst), P, Slot_Id (Src));
         Lemma_Set_Below (Store, Old, P, Slot_Id (Dst), Counter, Counter);
      end;
      return Status_Ok;
   end Derive;

   function Transfer (From_Proc, From_Slot, To_Proc, To_Slot : U64) return U64 is
      Old : constant Cap_Store := Store with Ghost;
   begin
      Lemma_Unchanged (Old);

      if not Valid_Proc (From_Proc)
        or else not Valid_Proc (To_Proc)
        or else not Valid_Slot (From_Slot)
        or else not Valid_Slot (To_Slot)
      then
         return Status_Invalid;
      end if;

      if Store (Proc_Id (From_Proc)) (Slot_Id (From_Slot)).Kind = None then
         return Status_Denied;
      end if;

      if Store (Proc_Id (To_Proc)) (Slot_Id (To_Slot)).Kind /= None then
         return Status_Occupied;
      end if;

      Store (Proc_Id (To_Proc)) (Slot_Id (To_Slot)) :=
        Store (Proc_Id (From_Proc)) (Slot_Id (From_Slot));
      Lemma_One_Copy
        (Store, Old,
         Proc_Id (To_Proc), Slot_Id (To_Slot),
         Proc_Id (From_Proc), Slot_Id (From_Slot));
      Lemma_Set_Below (Store, Old, Proc_Id (To_Proc), Slot_Id (To_Slot), Counter, Counter);
      return Status_Ok;
   end Transfer;

   --  Busca la capability que mantiene viva la marca.
   function Live (Object : Object_Id; Badge : U64) return Boolean with
     Global => (Input => Store),
     Post   => Live'Result = Badge_Live (Store, Object, Badge)
   is
   begin
      for P in Proc_Id loop
         for S in Slot_Id loop
            if Store (P) (S).Kind = Endpoint
              and then Store (P) (S).Object = Object
              and then Store (P) (S).Badge = Badge
            then
               pragma Assert (Badged_To (Store (P) (S), Object, Badge));
               return True;
            end if;
            pragma Loop_Invariant
              (for all T in Slot_Id'First .. S =>
                 not Badged_To (Store (P) (T), Object, Badge));
         end loop;
         pragma Loop_Invariant
           (for all Q in Proc_Id'First .. P =>
              (for all T in Slot_Id => not Badged_To (Store (Q) (T), Object, Badge)));
      end loop;
      return False;
   end Live;

   procedure Delete_Noting (Proc, Slot : U64; Status, Gone : out U64) is
      Old : constant Cap_Store := Store with Ghost;
   begin
      Lemma_Unchanged (Old);
      Gone := No_Object;

      if not Valid_Proc (Proc) or else not Valid_Slot (Slot) then
         Status := Status_Invalid;
         return;
      end if;

      declare
         P : constant Proc_Id := Proc_Id (Proc);
         S : constant Slot_Id := Slot_Id (Slot);
         C : constant Cap := Store (P) (S);
      begin
         if C.Kind = None then
            Status := Status_Denied;
            return;
         end if;

         Store (P) (S) := Empty;
         Lemma_Only_Removed (Store, Old);
         Lemma_Set_Below (Store, Old, P, S, Counter, Counter);

         --  Con el hueco ya vacío: si nadie más lleva la marca, era la última.
         if C.Kind = Endpoint and then C.Badge /= 0 and then not Live (C.Object, C.Badge) then
            Gone := U64 (C.Object);
         end if;
         Status := Status_Ok;
      end;
   end Delete_Noting;

   function Badge_Live_At (Object, Badge : U64) return U64 is
   begin
      if Object >= U64 (Max_Objects) then
         return 0;
      end if;
      return (if Live (Object_Id (Object), Badge) then 1 else 0);
   end Badge_Live_At;


   function Give (From_Proc, From_Slot, To_Proc, To_Slot, Rights : U64) return U64 is
      Old : constant Cap_Store := Store with Ghost;
   begin
      Lemma_Unchanged (Old);

      if not Valid_Proc (From_Proc)
        or else not Valid_Proc (To_Proc)
        or else not Valid_Slot (From_Slot)
        or else not Valid_Slot (To_Slot)
        or else not Valid_Rights (Rights)
      then
         return Status_Invalid;
      end if;

      declare
         P    : constant Proc_Id := Proc_Id (To_Proc);
         S    : constant Slot_Id := Slot_Id (To_Slot);
         From : constant Cap := Store (Proc_Id (From_Proc)) (Slot_Id (From_Slot));
         Copy : constant Cap :=
           (Kind   => From.Kind,
            Object => From.Object,
            Send   => (Rights and Right_Send) /= 0,
            Recv   => (Rights and Right_Recv) /= 0,
            Grant  => (Rights and Right_Grant) /= 0,
            Badge  => From.Badge);
      begin
         if From.Kind = None
           or else (Copy.Send and then not From.Send)
           or else (Copy.Recv and then not From.Recv)
           or else (Copy.Grant and then not From.Grant)
         then
            return Status_Denied;
         end if;

         if Store (P) (S).Kind /= None then
            return Status_Occupied;
         end if;

         Store (P) (S) := Copy;
         Lemma_One_Copy (Store, Old, P, S, Proc_Id (From_Proc), Slot_Id (From_Slot));
         Lemma_Set_Below (Store, Old, P, S, Counter, Counter);
      end;
      return Status_Ok;
   end Give;

   procedure Mint
     (From_Proc, From_Slot, To_Proc, To_Slot, Rights : U64;
      Status, Badge                                   : out U64)
   is
      Old      : constant Cap_Store := Store with Ghost;
      Old_Next : constant U64 := Counter with Ghost;
   begin
      Badge := 0;

      if not Valid_Proc (From_Proc)
        or else not Valid_Proc (To_Proc)
        or else not Valid_Slot (From_Slot)
        or else not Valid_Slot (To_Slot)
        or else not Valid_Rights (Rights)
      then
         Status := Status_Invalid;
         return;
      end if;

      declare
         P    : constant Proc_Id := Proc_Id (To_Proc);
         S    : constant Slot_Id := Slot_Id (To_Slot);
         From : constant Cap := Store (Proc_Id (From_Proc)) (Slot_Id (From_Slot));
         Copy : constant Cap :=
           (Kind   => Endpoint,
            Object => From.Object,
            Send   => (Rights and Right_Send) /= 0,
            Recv   => (Rights and Right_Recv) /= 0,
            Grant  => (Rights and Right_Grant) /= 0,
            Badge  => Counter);
      begin
         if From.Kind /= Endpoint
           or else not From.Grant
           or else (Copy.Send and then not From.Send)
           or else (Copy.Recv and then not From.Recv)
           or else (Copy.Grant and then not From.Grant)
         then
            Status := Status_Denied;
            return;
         end if;

         if Store (P) (S).Kind /= None then
            Status := Status_Occupied;
            return;
         end if;

         if Counter = U64'Last then
            Status := Status_Exhausted;
            return;
         end if;

         Store (P) (S) := Copy;
         Badge := Counter;
         Counter := Counter + 1;
         Lemma_Set_Below (Store, Old, P, S, Counter, Old_Next);
         Status := Status_Ok;
      end;
   end Mint;

   function Badges_Ok return U64 is
   begin
      if Counter < Minted_First then
         return 0;
      end if;
      for P in Proc_Id loop
         for S in Slot_Id loop
            if Store (P) (S).Badge >= Counter then
               return 0;
            end if;
            pragma Loop_Invariant
              (for all T in Slot_Id'First .. S => Store (P) (T).Badge < Counter);
         end loop;
         pragma Loop_Invariant
           (for all Q in Proc_Id'First .. P =>
              (for all T in Slot_Id => Store (Q) (T).Badge < Counter));
      end loop;
      return 1;
   end Badges_Ok;

   function Next_Badge return U64 is (Counter);

end Cap_Core;
