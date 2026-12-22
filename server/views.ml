(* The views a connection holds (View, protocol 16): the database as it was after a past group, read only, or a fork
   of it whose writes stay in it. A view's id, from Wire.view_base up and never given twice on a connection, is named
   in place of a database. A connection holds [max] views at most; one unused [idle] milliseconds is closed (the
   server's ticker looks every second), and all are closed with the connection. The reading thread adds, finds and
   removes them, the ticker closes the idle ones: under the table's lock. *)

let max = Wire.max_views
let idle = 600_000

(* the changes all the views of a server hold, every connection's: undone for a past view, written in a Suppose
   view (each of which holds History.cap at most); a view or a write in one past it is refused too_large *)
let budget = ref 4_000_000

type 'a entry = { id : int; value : 'a; mutable last : int }
type 'a t = { m : Mutex.t; mutable items : 'a entry list; mutable next : int }

let create () = { m = Mutex.create (); items = []; next = Wire.view_base }

(* is an id one of a view's (held or not): no database's index reaches them *)
let is_view id = id >= Wire.view_base

(* a new view, or None past [max]; its id *)
let add t ~now value =
  Mutex.protect t.m (fun () ->
      if List.length t.items >= max then None
      else begin
        let id = t.next in
        t.next <- t.next + 1;
        t.items <- { id; value; last = now } :: t.items;
        Some id
      end)

(* a view by its id, its use now *)
let find t ~now id =
  Mutex.protect t.m (fun () ->
      match List.find_opt (fun e -> e.id = id) t.items with
      | Some e -> e.last <- now; Some e.value
      | None -> None)

let remove t id =
  Mutex.protect t.m (fun () ->
      match List.partition (fun e -> e.id = id) t.items with
      | [ e ], rest -> t.items <- rest; Some e.value
      | _ -> None)

(* the views unused for [idle] ms, taken out (the caller closes them) *)
let take_idle t ~now =
  Mutex.protect t.m (fun () ->
      let old, live = List.partition (fun e -> now - e.last >= idle) t.items in
      t.items <- live;
      List.map (fun e -> e.value) old)

let take_all t =
  Mutex.protect t.m (fun () ->
      let l = t.items in
      t.items <- [];
      List.map (fun e -> e.value) l)
