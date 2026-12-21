(* The names and separators a formula prints in a database's language (cepheus.Locale): "en" or "fr", as the Unicode
   CLDR gives them (months and days, their abbreviations, the decimal and grouping signs). TEXT, FIXED and DOLLAR take
   English format codes whatever the language; only what they print follows it. *)

type t = {
  months : string array;  (** January first *)
  months_short : string array;
  days : string array;  (** Sunday first *)
  days_short : string array;
  decimal : string;
  group : string;
  am : string;
  pm : string;
}

let en =
  {
    months = [| "January"; "February"; "March"; "April"; "May"; "June"; "July"; "August"; "September"; "October"; "November"; "December" |];
    months_short = [| "Jan"; "Feb"; "Mar"; "Apr"; "May"; "Jun"; "Jul"; "Aug"; "Sep"; "Oct"; "Nov"; "Dec" |];
    days = [| "Sunday"; "Monday"; "Tuesday"; "Wednesday"; "Thursday"; "Friday"; "Saturday" |];
    days_short = [| "Sun"; "Mon"; "Tue"; "Wed"; "Thu"; "Fri"; "Sat" |];
    decimal = ".";
    group = ",";
    am = "AM";
    pm = "PM";
  }

(* CLDR fr: the grouping sign is U+202F (a narrow no-break space) *)
let fr =
  {
    months = [| "janvier"; "février"; "mars"; "avril"; "mai"; "juin"; "juillet"; "août"; "septembre"; "octobre"; "novembre"; "décembre" |];
    months_short = [| "janv."; "févr."; "mars"; "avr."; "mai"; "juin"; "juil."; "août"; "sept."; "oct."; "nov."; "déc." |];
    days = [| "dimanche"; "lundi"; "mardi"; "mercredi"; "jeudi"; "vendredi"; "samedi" |];
    days_short = [| "dim."; "lun."; "mar."; "mer."; "jeu."; "ven."; "sam." |];
    decimal = ",";
    group = "\xE2\x80\xAF";
    am = "AM";
    pm = "PM";
  }

(** The languages a database's formulas may print in. *)
let languages = [ "en"; "fr" ]

let of_language = function "fr" -> fr | _ -> en
