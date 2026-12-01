--  SPDX-License-Identifier: GPL-3.0-or-later
--  Capabilities: la única forma de que un proceso actúe sobre un objeto.
--
--  Teorema (Covered): tras cualquier operación que un proceso pueda pedir, cada
--  capability existente estaba ya en el sistema, o deriva de una que tenía al
--  menos esos derechos y el mismo objeto. La autoridad total nunca aumenta: una
--  capability no se puede falsificar ni ampliar.
--
--  Grant es la raíz de la autoridad. Solo la usa el kernel al crear un proceso
--  y ninguna llamada al sistema conduce a ella.
--
--  Marcas (Hito 39). Cada capability lleva una marca (Badge) que solo pone el
--  kernel al concederla (Grant_Badged). Derivar y ceder la conservan: Covered
--  exige la misma marca, así que ningún proceso puede fabricar una
--  capability con la marca de otro ni quitarle la suya. Quien recibe por un
--  endpoint ve la marca de la capability con que le enviaron: sabe qué
--  cliente es, sin poder ser engañado.
--
--  Avisos (Hito 40). Un servidor guarda estado por marca (los manejadores de
--  cada cliente). Cuando desaparece la última capability con una marca hacia
--  su endpoint, el kernel debe avisarle: ese cliente ya no volverá. Las
--  capabilities solo desaparecen por Delete_Noting (no hay otra operación
--  que las quite: tampoco al morir un proceso, que vacía sus huecos uno a
--  uno con ella), y Delete_Noting dice qué endpoint perdió su última
--  capability con esa marca (Dies), y solo entonces.
--
--  Teorema (Lemma_No_Lost_Notice): en cualquier historia de operaciones
--  (las que solo añaden capabilities, Adds_Only, y Delete_Noting), si una
--  marca hacia un endpoint estaba viva al principio y ya no lo está al
--  final, alguno de los pasos avisó a ese endpoint. Ningún aviso se pierde.
--
--  Marcas nuevas (Hito 41). Un proceso que crea otro puede darle una
--  capability de un endpoint con una marca nueva (Mint), si la suya tiene el
--  derecho Grant. El kernel la saca de un contador (Next_Badge) que empieza
--  en Minted_First (2**63) y solo sube; las marcas que concede el kernel
--  (Grant_Badged) son menores que Minted_First. Toda capability lleva una
--  marca menor que el contador (Badges_Below), lo que vale al empezar
--  (Initial_Condition) y cada operación conserva (Fresh_Kept). Mint da el
--  valor del contador y lo sube.
--
--  Teorema (Lemma_Never_Reused): en cualquier historia de operaciones que
--  conserven Fresh_Kept, la marca que Mint daría en un momento no la llevó
--  ninguna capability en ningún momento anterior. Un servidor nunca confunde
--  a un cliente nuevo con uno que se fue, aunque aún no haya atendido su
--  aviso.
--
--  Mint es, con Grant, la otra raíz de autoridad: crea una identidad nueva,
--  no un derecho nuevo. La capability creada nombra el mismo endpoint, con
--  derechos que ya tenía su origen (Minted), y nada más cambia.
--
--  No es reentrante: quien llama debe tener las interrupciones apagadas.

pragma Unevaluated_Use_Of_Old (Allow);

package Cap_Core with
  SPARK_Mode,
  Abstract_State    => State,
  Initializes       => State,
  Initial_Condition => Badges_Below (Snapshot, Next_Snapshot)
is
   type U64 is mod 2**64 with Size => 64;

   Max_Procs   : constant := 4;
   Max_Slots   : constant := 16;
   Max_Objects : constant := 4;

   type Proc_Id is range 1 .. Max_Procs;
   type Slot_Id is range 0 .. Max_Slots - 1;
   type Object_Id is range 0 .. Max_Objects - 1;

   --  Sched: autoriza a fijar prioridad y presupuesto propios; el objeto es la
   --  prioridad máxima que se puede pedir.
   --  Region: una región de memoria compartida (objeto = región - 1). Recv
   --  autoriza a mapearla para leer; Send, además, para escribir.
   --  Program: autoriza a crear procesos con un programa (Hito 41).
   --  Process: un proceso creado por otro; Recv deja saber cómo terminó y
   --  Send, matarlo (Hito 41).
   type Cap_Kind is (None, Endpoint, Console, Device, Sched, Region, Program, Process);

   type Cap is record
      Kind   : Cap_Kind;
      Object : Object_Id;
      Send   : Boolean;
      Recv   : Boolean;
      Grant  : Boolean;
      Badge  : U64;
   end record;

   type Cap_Table is array (Slot_Id) of Cap;
   type Cap_Store is array (Proc_Id) of Cap_Table;

   Status_Ok       : constant U64 := 0;
   Status_Invalid  : constant U64 := 1;
   Status_Denied   : constant U64 := 2;
   Status_Occupied : constant U64 := 3;
   Status_Exhausted : constant U64 := 4;

   No_Object : constant U64 := U64'Last;

   --  Las marcas nuevas (Mint) van desde aquí; las del kernel, por debajo.
   Minted_First : constant U64 := 2**63;

   Right_Send  : constant U64 := 1;
   Right_Recv  : constant U64 := 2;
   Right_Grant : constant U64 := 4;

   function Valid_Proc (Proc : U64) return Boolean is
     (Proc >= 1 and then Proc <= U64 (Max_Procs));

   function Valid_Slot (Slot : U64) return Boolean is
     (Slot < U64 (Max_Slots));

   function Valid_Kind (Kind : U64) return Boolean is
     (Kind >= 1 and then Kind <= 7);

   function Decode_Kind (Kind : U64) return Cap_Kind is
     (if Kind = 1 then Endpoint
      elsif Kind = 2 then Console
      elsif Kind = 3 then Device
      elsif Kind = 4 then Sched
      elsif Kind = 5 then Region
      elsif Kind = 6 then Program
      else Process)
   with Pre => Valid_Kind (Kind);

   function Has_Right (C : Cap; Right : U64) return Boolean is
     (case Right is
        when Right_Send  => C.Send,
        when Right_Recv  => C.Recv,
        when Right_Grant => C.Grant,
        when others      => False);

   --  Src tiene el mismo objeto, la misma marca y al menos los derechos de C.
   function Subsumes (Src, C : Cap) return Boolean is
     (Src.Kind /= None
      and then Src.Kind = C.Kind
      and then Src.Object = C.Object
      and then Src.Badge = C.Badge
      and then (if C.Send then Src.Send)
      and then (if C.Recv then Src.Recv)
      and then (if C.Grant then Src.Grant));

   function Is_Covered (C : Cap; Before : Cap_Store) return Boolean is
     (C.Kind = None
      or else
        (for some P in Proc_Id =>
           (for some S in Slot_Id => Subsumes (Before (P) (S), C))))
   with Ghost;

   function Covered (After, Before : Cap_Store) return Boolean is
     (for all P in Proc_Id =>
        (for all S in Slot_Id => Is_Covered (After (P) (S), Before)))
   with Ghost;

   --  La marca ya la llevaba alguna capability de Before.
   function Badge_Known (Badge : U64; Before : Cap_Store) return Boolean is
     (for some P in Proc_Id =>
        (for some S in Slot_Id =>
           Before (P) (S).Kind /= None and then Before (P) (S).Badge = Badge))
   with Ghost;

   --  Marcas imposibles de falsificar: tras cualquier operación que pida un
   --  proceso (Covered), toda capability lleva una marca que ya existía.
   procedure Lemma_Badges_Kept (After, Before : Cap_Store) with
     Ghost,
     Global => null,
     Pre    => Covered (After, Before),
     Post   =>
       (for all P in Proc_Id =>
          (for all S in Slot_Id =>
             (if After (P) (S).Kind /= None
              then Badge_Known (After (P) (S).Badge, Before))));

   --  Las tablas de los demás procesos no han cambiado.
   function Others_Unchanged (After, Before : Cap_Store; P : Proc_Id) return Boolean is
     (for all Q in Proc_Id => (if Q /= P then After (Q) = Before (Q)))
   with Ghost;

   function Snapshot return Cap_Store with
     Ghost,
     Global => (Input => State);

   --  El contador de marcas nuevas (Hito 41).
   function Next_Snapshot return U64 with
     Ghost,
     Global => (Input => State);

   ------------------------------------------------------------------
   --  Marcas vivas y avisos (Hito 40)
   ------------------------------------------------------------------

   --  C es una capability del endpoint Object con la marca Badge.
   function Badged_To (C : Cap; Object : Object_Id; Badge : U64) return Boolean is
     (C.Kind = Endpoint and then C.Object = Object and then C.Badge = Badge)
   with Ghost;

   --  Alguien tiene todavía una capability de ese endpoint con esa marca.
   function Badge_Live (S : Cap_Store; Object : Object_Id; Badge : U64) return Boolean is
     (for some P in Proc_Id =>
        (for some T in Slot_Id => Badged_To (S (P) (T), Object, Badge)))
   with Ghost;

   --  Vaciar el hueco (P, S) de Before dejó After sin ninguna capability con
   --  la marca (no nula) que tenía hacia su endpoint.
   function Dies (Before, After : Cap_Store; P : Proc_Id; S : Slot_Id) return Boolean is
     (Before (P) (S).Kind = Endpoint
      and then Before (P) (S).Badge /= 0
      and then not Badge_Live (After, Before (P) (S).Object, Before (P) (S).Badge))
   with Ghost;

   --  Un paso que solo llena huecos vacíos: no quita ninguna capability.
   function Adds_Only (After, Before : Cap_Store) return Boolean is
     (for all P in Proc_Id =>
        (for all S in Slot_Id =>
           Before (P) (S).Kind = None or else After (P) (S) = Before (P) (S)))
   with Ghost;

   --  Un paso que vacía el hueco (P, S) y nada más, y que avisa (Notice) al
   --  endpoint si con él murió la última capability con esa marca.
   function Removes_One
     (After, Before : Cap_Store; P : Proc_Id; S : Slot_Id; Notice : U64) return Boolean
   is
     (After (P) (S).Kind = None
      and then
        (for all Q in Proc_Id =>
           (for all T in Slot_Id =>
              (if Q /= P or else T /= S then After (Q) (T) = Before (Q) (T))))
      and then (if Dies (Before, After, P, S) then Notice = U64 (Before (P) (S).Object)))
   with Ghost;

   function Step_Noted
     (After, Before : Cap_Store; P : Proc_Id; S : Slot_Id; Notice : U64) return Boolean
   is
     (Adds_Only (After, Before) or else Removes_One (After, Before, P, S, Notice))
   with Ghost;

   --  Una historia de tablas; W (K) y N (K) son el hueco vaciado y el aviso
   --  del paso que lleva de H (K) a H (K + 1) (sin uso si solo añade).
   type Store_History is array (Natural range <>) of Cap_Store with Ghost;

   type Place is record
      Proc : Proc_Id;
      Slot : Slot_Id;
   end record with Ghost;

   type Place_List is array (Natural range <>) of Place with Ghost;
   type Notice_List is array (Natural range <>) of U64 with Ghost;

   function Steps_Noted (H : Store_History; W : Place_List; N : Notice_List) return Boolean is
     (H'First = W'First
      and then H'First = N'First
      and then H'Last = W'Last
      and then H'Last = N'Last
      and then
        (for all K in H'Range =>
           (if K < H'Last
            then Step_Noted (H (K + 1), H (K), W (K).Proc, W (K).Slot, N (K)))))
   with Ghost;

   --  En un paso, si una marca muere, el paso avisa a su endpoint.
   procedure Lemma_Step_Notice
     (After, Before : Cap_Store;
      P             : Proc_Id;
      S             : Slot_Id;
      Notice        : U64;
      Object        : Object_Id;
      Badge         : U64)
   with
     Ghost,
     Global => null,
     Pre    =>
       Step_Noted (After, Before, P, S, Notice)
       and then Badge /= 0
       and then Badge_Live (Before, Object, Badge)
       and then not Badge_Live (After, Object, Badge),
     Post   => Notice = U64 (Object);

   --  Ningún aviso se pierde: si al final de la historia ya no queda la
   --  marca que había al principio, algún paso avisó a ese endpoint.
   procedure Lemma_No_Lost_Notice
     (H      : Store_History;
      W      : Place_List;
      N      : Notice_List;
      Object : Object_Id;
      Badge  : U64)
   with
     Ghost,
     Global => null,
     Pre    =>
       H'Length >= 1
       and then H'Last < Natural'Last
       and then Steps_Noted (H, W, N)
       and then Badge /= 0
       and then Badge_Live (H (H'First), Object, Badge)
       and then not Badge_Live (H (H'Last), Object, Badge),
     Post   => (for some K in H'First .. H'Last - 1 => N (K) = U64 (Object));

   ------------------------------------------------------------------
   --  Marcas que nunca se repiten (Hito 41)
   ------------------------------------------------------------------

   --  Toda capability lleva una marca menor que Next, y Next está en el
   --  rango de las marcas nuevas (así nunca es 0, que es no tener marca).
   function Badges_Below (S : Cap_Store; Next : U64) return Boolean is
     (Next >= Minted_First
      and then
        (for all P in Proc_Id =>
           (for all T in Slot_Id => S (P) (T).Badge < Next)))
   with Ghost;

   --  Un paso que no baja el contador y conserva Badges_Below.
   function Fresh_Kept (After, Before : Cap_Store; Next_After, Next_Before : U64) return Boolean is
     (Next_After >= Next_Before
      and then
        (if Badges_Below (Before, Next_Before) then Badges_Below (After, Next_After)))
   with Ghost;

   --  Solo cambió el hueco (P, S).
   function Changes_Only (After, Before : Cap_Store; P : Proc_Id; S : Slot_Id) return Boolean is
     (for all Q in Proc_Id =>
        (for all T in Slot_Id =>
           (if Q /= P or else T /= S then After (Q) (T) = Before (Q) (T))))
   with Ghost;

   --  C es una capability nueva del mismo endpoint que Src, con la marca
   --  Badge y derechos que Src tiene. Src debe tener Grant.
   function Minted (Src, C : Cap; Badge : U64) return Boolean is
     (Src.Kind = Endpoint
      and then Src.Grant
      and then C.Kind = Endpoint
      and then C.Object = Src.Object
      and then C.Badge = Badge
      and then (if C.Send then Src.Send)
      and then (if C.Recv then Src.Recv)
      and then (if C.Grant then Src.Grant))
   with Ghost;

   --  Una historia de tablas con el valor del contador en cada momento.
   type Next_List is array (Natural range <>) of U64 with Ghost;

   function Steps_Fresh (H : Store_History; X : Next_List) return Boolean is
     (H'First = X'First
      and then H'Last = X'Last
      and then
        (for all K in H'Range =>
           (if K < H'Last then Fresh_Kept (H (K + 1), H (K), X (K + 1), X (K)))))
   with Ghost;

   --  La marca que Mint daría en el momento K (X (K)) no la llevó ninguna
   --  capability antes ni entonces.
   procedure Lemma_Never_Reused (H : Store_History; X : Next_List; K : Natural) with
     Ghost,
     Global => null,
     Pre    =>
       H'Length >= 1
       and then Steps_Fresh (H, X)
       and then Badges_Below (H (H'First), X (H'First))
       and then K in H'Range,
     Post   => (for all J in H'First .. K => not Badge_Known (X (K), H (J)));

   --  Raíz de la autoridad: solo para el kernel. Exige un hueco libre.
   function Grant
     (Proc, Slot, Kind, Object, Rights : U64) return U64
   with
     Side_Effects,
     Global        => (In_Out => State),
     Post          =>
       Adds_Only (Snapshot, Snapshot'Old)
       and then Fresh_Kept (Snapshot, Snapshot'Old, Next_Snapshot, Next_Snapshot'Old)
       and then
         (if Grant'Result = Status_Ok
          then Valid_Proc (Proc)
            and then Others_Unchanged (Snapshot, Snapshot'Old, Proc_Id (Proc))),
     Export,
     Convention    => C,
     External_Name => "fb_cap_grant";

   --  Como Grant, con una marca. Solo para el kernel, y menor que
   --  Minted_First: Mint nunca la repetirá.
   function Grant_Badged
     (Proc, Slot, Kind, Object, Rights, Badge : U64) return U64
   with
     Side_Effects,
     Global        => (In_Out => State),
     Post          =>
       Adds_Only (Snapshot, Snapshot'Old)
       and then Fresh_Kept (Snapshot, Snapshot'Old, Next_Snapshot, Next_Snapshot'Old)
       and then
         (if Grant_Badged'Result = Status_Ok
          then Valid_Proc (Proc)
            and then Valid_Slot (Slot)
            and then Badge < Minted_First
            and then Snapshot (Proc_Id (Proc)) (Slot_Id (Slot)).Badge = Badge
            and then Others_Unchanged (Snapshot, Snapshot'Old, Proc_Id (Proc))),
     Export,
     Convention    => C,
     External_Name => "fb_cap_grant_badged";

   --  La marca de la capability del hueco (0 si no hay ninguna).
   function Badge_Of (Proc, Slot : U64) return U64 with
     Global        => (Input => State),
     Post          =>
       (if Valid_Proc (Proc) and then Valid_Slot (Slot)
        then Badge_Of'Result = Snapshot (Proc_Id (Proc)) (Slot_Id (Slot)).Badge
        else Badge_Of'Result = 0),
     Export,
     Convention    => C,
     External_Name => "fb_cap_badge";

   --  Objeto de la capability si tiene ese tipo y ese derecho, o No_Object.
   function Check (Proc, Slot, Kind, Right : U64) return U64 with
     Global        => (Input => State),
     Post          =>
       (if Check'Result /= No_Object
        then Valid_Proc (Proc)
          and then Valid_Slot (Slot)
          and then Valid_Kind (Kind)
          and then Snapshot (Proc_Id (Proc)) (Slot_Id (Slot)).Kind = Decode_Kind (Kind)
          and then Has_Right (Snapshot (Proc_Id (Proc)) (Slot_Id (Slot)), Right)
          and then Check'Result
                     = U64 (Snapshot (Proc_Id (Proc)) (Slot_Id (Slot)).Object)),
     Export,
     Convention    => C,
     External_Name => "fb_cap_check";

   function Can_Receive (C : Cap; Object : U64) return Boolean is
     (C.Kind = Endpoint and then C.Recv and then U64 (C.Object) = Object);

   --  1 si el proceso puede recibir de ese endpoint.
   function Holds_Receive (Proc, Object : U64) return U64 with
     Global        => (Input => State),
     Post          =>
       (if Holds_Receive'Result = 1
        then Valid_Proc (Proc)
          and then (for some S in Slot_Id =>
                      Can_Receive (Snapshot (Proc_Id (Proc)) (S), Object))),
     Export,
     Convention    => C,
     External_Name => "fb_cap_holds_receive";

   --  1 si algún otro proceso puede recibir de ese endpoint. Si devuelve 0, el
   --  endpoint se queda sin servidor cuando Proc desaparezca.
   function Other_Receiver (Proc, Object : U64) return U64 with
     Global        => (Input => State),
     Post          =>
       (if Valid_Proc (Proc)
        then
          (Other_Receiver'Result = 0 or else Other_Receiver'Result = 1)
          and then
            (Other_Receiver'Result = 1)
            = (for some Q in Proc_Id =>
                 Q /= Proc_Id (Proc)
                 and then (for some S in Slot_Id =>
                             Can_Receive (Snapshot (Q) (S), Object)))),
     Export,
     Convention    => C,
     External_Name => "fb_cap_other_receiver";

   --  1 si alguna capability de algún proceso es de ese tipo y nombra ese
   --  objeto, 0 si no. Para saber si un objeto ya no lo alcanza nadie.
   function Refers (Kind, Object : U64) return U64 with
     Global        => (Input => State),
     Post          =>
       (if Valid_Kind (Kind) and then Object < U64 (Max_Objects)
        then (Refers'Result = 1)
             = (for some P in Proc_Id =>
                  (for some S in Slot_Id =>
                     Snapshot (P) (S).Kind = Decode_Kind (Kind)
                     and then U64 (Snapshot (P) (S).Object) = Object))
        else Refers'Result = 0),
     Export,
     Convention    => C,
     External_Name => "fb_cap_refers";

   --  Indica si hay una capability en ese hueco.
   function Held (Proc, Slot : U64) return U64 with
     Global        => (Input => State),
     Export,
     Convention    => C,
     External_Name => "fb_cap_held";

   --  Crea en Dst una copia de Src con los derechos pedidos. Se rechaza si
   --  pide alguno que Src no tiene.
   function Derive (Proc, Src, Dst, Rights : U64) return U64 with
     Side_Effects,
     Global        => (In_Out => State),
     Post          =>
       Covered (Snapshot, Snapshot'Old)
       and then Adds_Only (Snapshot, Snapshot'Old)
       and then Fresh_Kept (Snapshot, Snapshot'Old, Next_Snapshot, Next_Snapshot'Old)
       and then
         (if Valid_Proc (Proc)
          then Others_Unchanged (Snapshot, Snapshot'Old, Proc_Id (Proc)))
       and then
         (if Derive'Result = Status_Ok
          then Valid_Proc (Proc)
            and then Valid_Slot (Src)
            and then Valid_Slot (Dst)
            and then Subsumes
                       (Snapshot'Old (Proc_Id (Proc)) (Slot_Id (Src)),
                        Snapshot (Proc_Id (Proc)) (Slot_Id (Dst)))),
     Export,
     Convention    => C,
     External_Name => "fb_cap_derive";

   --  Copia una capability a otro proceso.
   function Transfer (From_Proc, From_Slot, To_Proc, To_Slot : U64) return U64 with
     Side_Effects,
     Global        => (In_Out => State),
     Post          =>
       Covered (Snapshot, Snapshot'Old)
       and then Adds_Only (Snapshot, Snapshot'Old)
       and then Fresh_Kept (Snapshot, Snapshot'Old, Next_Snapshot, Next_Snapshot'Old)
       and then
         (if Valid_Proc (To_Proc)
          then Others_Unchanged (Snapshot, Snapshot'Old, Proc_Id (To_Proc)))
       and then
         (if Transfer'Result = Status_Ok
          then Valid_Proc (From_Proc)
            and then Valid_Proc (To_Proc)
            and then Valid_Slot (From_Slot)
            and then Valid_Slot (To_Slot)
            and then Snapshot (Proc_Id (To_Proc)) (Slot_Id (To_Slot))
                       = Snapshot'Old (Proc_Id (From_Proc)) (Slot_Id (From_Slot))),
     Export,
     Convention    => C,
     External_Name => "fb_cap_transfer";

   --  Vacía un hueco: la única operación que quita capabilities (también al
   --  morir un proceso, hueco a hueco). Gone es el endpoint al que hay que
   --  avisar si con ella murió la última capability con esa marca hacia él,
   --  o No_Object si no murió ninguna.
   procedure Delete_Noting (Proc, Slot : U64; Status, Gone : out U64) with
     Global        => (In_Out => State),
     Post          =>
       Covered (Snapshot, Snapshot'Old)
       and then Fresh_Kept (Snapshot, Snapshot'Old, Next_Snapshot, Next_Snapshot'Old)
       and then
         (if Status = Status_Ok
          then Valid_Proc (Proc)
            and then Valid_Slot (Slot)
            and then Snapshot'Old (Proc_Id (Proc)) (Slot_Id (Slot)).Kind /= None
            and then Removes_One
                       (Snapshot, Snapshot'Old, Proc_Id (Proc), Slot_Id (Slot), Gone)
            --  Y solo avisa si de verdad murió la última.
            and then
              (Gone = No_Object
               or else Dies (Snapshot'Old, Snapshot, Proc_Id (Proc), Slot_Id (Slot)))
          else Snapshot = Snapshot'Old
            and then Gone = No_Object
            and then (Status = Status_Invalid or else Status = Status_Denied)),
     Export,
     Convention    => C,
     External_Name => "fb_cap_delete_noting";

   --  1 si alguna capability del endpoint Object lleva la marca Badge, 0 si
   --  no. El servidor lo pregunta al recibir un aviso, por cada cliente.
   function Badge_Live_At (Object, Badge : U64) return U64 with
     Global        => (Input => State),
     Post          =>
       (if Object < U64 (Max_Objects)
        then Badge_Live_At'Result <= 1
          and then
            (Badge_Live_At'Result = 1)
            = Badge_Live (Snapshot, Object_Id (Object), Badge)
        else Badge_Live_At'Result = 0),
     Export,
     Convention    => C,
     External_Name => "fb_cap_badge_live";

   --  Copia una capability de un proceso a otro con los derechos pedidos,
   --  como Derive entre dos procesos: se rechaza si pide alguno que el
   --  origen no tiene. Conserva la marca. Para dar capabilities a un hijo.
   function Give (From_Proc, From_Slot, To_Proc, To_Slot, Rights : U64) return U64 with
     Side_Effects,
     Global        => (In_Out => State),
     Post          =>
       Covered (Snapshot, Snapshot'Old)
       and then Adds_Only (Snapshot, Snapshot'Old)
       and then Fresh_Kept (Snapshot, Snapshot'Old, Next_Snapshot, Next_Snapshot'Old)
       and then
         (if Valid_Proc (To_Proc)
          then Others_Unchanged (Snapshot, Snapshot'Old, Proc_Id (To_Proc)))
       and then
         (if Give'Result = Status_Ok
          then Valid_Proc (From_Proc)
            and then Valid_Proc (To_Proc)
            and then Valid_Slot (From_Slot)
            and then Valid_Slot (To_Slot)
            and then Subsumes
                       (Snapshot'Old (Proc_Id (From_Proc)) (Slot_Id (From_Slot)),
                        Snapshot (Proc_Id (To_Proc)) (Slot_Id (To_Slot)))),
     Export,
     Convention    => C,
     External_Name => "fb_cap_give";

   --  Como Give para un endpoint, pero con una marca nueva (Badge): la de
   --  ninguna capability que haya existido. El origen debe tener Grant.
   procedure Mint
     (From_Proc, From_Slot, To_Proc, To_Slot, Rights : U64;
      Status, Badge                                   : out U64)
   with
     Global        => (In_Out => State),
     Post          =>
       Adds_Only (Snapshot, Snapshot'Old)
       and then Fresh_Kept (Snapshot, Snapshot'Old, Next_Snapshot, Next_Snapshot'Old)
       and then
         (if Status = Status_Ok
          then Valid_Proc (From_Proc)
            and then Valid_Proc (To_Proc)
            and then Valid_Slot (From_Slot)
            and then Valid_Slot (To_Slot)
            and then Changes_Only (Snapshot, Snapshot'Old, Proc_Id (To_Proc), Slot_Id (To_Slot))
            and then Minted
                       (Snapshot'Old (Proc_Id (From_Proc)) (Slot_Id (From_Slot)),
                        Snapshot (Proc_Id (To_Proc)) (Slot_Id (To_Slot)),
                        Badge)
            and then Badge = Next_Snapshot'Old
            and then Next_Snapshot = Badge + 1
            --  Nueva de verdad: ninguna capability la llevaba.
            and then
              (if Badges_Below (Snapshot'Old, Next_Snapshot'Old)
               then Badge >= Minted_First and then not Badge_Known (Badge, Snapshot'Old))
          else Snapshot = Snapshot'Old
            and then Next_Snapshot = Next_Snapshot'Old
            and then Badge = 0
            and then Status in Status_Invalid | Status_Denied | Status_Occupied | Status_Exhausted),
     Export,
     Convention    => C,
     External_Name => "fb_cap_mint";

   --  1 si toda capability lleva una marca menor que el contador, 0 si no.
   --  Para las pruebas: debe ser 1 siempre.
   function Badges_Ok return U64 with
     Global        => (Input => State),
     Post          =>
       Badges_Ok'Result <= 1
       and then (Badges_Ok'Result = 1) = Badges_Below (Snapshot, Next_Snapshot),
     Export,
     Convention    => C,
     External_Name => "fb_cap_badges_ok";

   --  El contador: la marca que dará el próximo Mint.
   function Next_Badge return U64 with
     Global        => (Input => State),
     Post          => Next_Badge'Result = Next_Snapshot,
     Export,
     Convention    => C,
     External_Name => "fb_cap_next_badge";

end Cap_Core;
