(* The languages of full-text search, as the core knows them: their names, and the numbers the runs store for them. The
   analyzer itself (its words, folding, stop words and stemmers) is the plugin's (search/analyze.ml, Search_hook). *)

type lang = Fr | En | Simple

let names = [ "fr"; "en"; "simple" ]
let of_name = function "fr" -> Some Fr | "en" -> Some En | "simple" -> Some Simple | _ -> None
let name = function Fr -> "fr" | En -> "en" | Simple -> "simple"

(* the numbers stored on disk: never reused for another language *)
let code = function Fr -> 1 | En -> 2 | Simple -> 3
let of_code = function 1 -> Some Fr | 2 -> Some En | 3 -> Some Simple | _ -> None

(* the analyzer's version, stored beside each index: bumped whenever the terms or words any text gives change *)
let version = 1
