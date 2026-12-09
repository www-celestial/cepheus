(* The times to live of a memory database's things (Expire: cepheus.Expire, Client.expire, the expire = of an
   Insert). Redis's EXPIRE (BSD licence; its expire.c and db.c) is the model, both of its ways:

   - lazy: a key past its time is gone when it is read. Here a read of the database (any request on it) first sweeps
     the things past their time ([due] says if one is), so that an expired thing is gone from every answer at once,
     a question as much as a Get;
   - active: a thread samples the keys with a time, ten times a second (Redis's hz), and removes those past it. Here
     the table is ordered by time, so the sweep takes exactly the things past their time, ten times a second (Net).

   A thing swept is deleted in each of its kinds (Resolve.Delete: its links do what their on_delete says), as one
   group whose why is "cepheus: expire". The table lives in memory, as the database does: a restart starts it
   empty with the database. A time to live is set again by a later Expire (the newest wins), and taken away by one
   of a negative number of seconds (Redis's PERSIST). *)

module Order = Set.Make (struct
  type t = int * int  (* the time (ms), the thing *)

  let compare = compare
end)

type t = { m : Mutex.t; by_thing : (int, int) Hashtbl.t; mutable order : Order.t }

let create () = { m = Mutex.create (); by_thing = Hashtbl.create 64; order = Order.empty }

let remove_locked t thing =
  match Hashtbl.find_opt t.by_thing thing with
  | Some at -> Hashtbl.remove t.by_thing thing; t.order <- Order.remove (at, thing) t.order
  | None -> ()

(* [thing] gone at [at] (ms since the epoch) *)
let set t thing at =
  Mutex.protect t.m (fun () ->
      remove_locked t thing;
      Hashtbl.replace t.by_thing thing at;
      t.order <- Order.add (at, thing) t.order)

(* its time to live taken away *)
let persist t thing = Mutex.protect t.m (fun () -> remove_locked t thing)

(* the things swept (or deleted otherwise) *)
let forget t things = Mutex.protect t.m (fun () -> List.iter (remove_locked t) things)

(* the time [thing] is gone at, if it has one *)
let deadline t thing = Mutex.protect t.m (fun () -> Hashtbl.find_opt t.by_thing thing)

(* a thing past its time at [now]: a read sweeps first *)
let due t now = Mutex.protect t.m (fun () -> match Order.min_elt_opt t.order with Some (at, _) -> at <= now | None -> false)

(* the things past their time at [now], oldest first, [limit] at most *)
let past ?(limit = max_int) t now =
  Mutex.protect t.m (fun () ->
      let rec go acc n s =
        if n >= limit then List.rev acc
        else
          match Order.min_elt_opt s with
          | Some ((at, x) as e) when at <= now -> go (x :: acc) (n + 1) (Order.remove e s)
          | _ -> List.rev acc
      in
      go [] 0 t.order)

let size t = Mutex.protect t.m (fun () -> Hashtbl.length t.by_thing)

(* emptied with its database (a Raft cluster's new leader holds it empty) *)
let clear t = Mutex.protect t.m (fun () -> Hashtbl.reset t.by_thing; t.order <- Order.empty)
