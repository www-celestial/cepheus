(* SHA-1, SHA-256, SHA-384 and SHA-512 (FIPS 180-4) for SPARQL's SHA1, SHA256, SHA384, SHA512 (MD5 is the standard
   library's Digest): the digest of a string's UTF-8 bytes in lowercase hexadecimal. 32-bit words in OCaml's ints
   (masked), 64-bit words in Int64. *)

let hex s = String.concat "" (List.init (String.length s) (fun i -> Printf.sprintf "%02x" (Char.code s.[i])))

(* the message padded to a multiple of [block] bytes, its bit length in the last [lenbytes] bytes, big-endian *)
let pad s block lenbytes =
  let n = String.length s in
  let total = ((n + 1 + lenbytes + block - 1) / block) * block in
  let b = Bytes.make total '\000' in
  Bytes.blit_string s 0 b 0 n;
  Bytes.set b n '\x80';
  let bits = n * 8 in
  for i = 0 to 7 do Bytes.set b (total - 1 - i) (Char.chr ((bits lsr (8 * i)) land 0xFF)) done;
  b

let m32 = 0xFFFFFFFF
let rotl x k = ((x lsl k) lor (x lsr (32 - k))) land m32
let rotr x k = ((x lsr k) lor (x lsl (32 - k))) land m32
let get32 b o = (Char.code (Bytes.get b o) lsl 24) lor (Char.code (Bytes.get b (o + 1)) lsl 16) lor (Char.code (Bytes.get b (o + 2)) lsl 8) lor Char.code (Bytes.get b (o + 3))

let out32 hs =
  let b = Buffer.create (4 * Array.length hs) in
  Array.iter (fun h -> for i = 3 downto 0 do Buffer.add_char b (Char.chr ((h lsr (8 * i)) land 0xFF)) done) hs;
  Buffer.contents b

let sha1 s =
  let b = pad s 64 8 in
  let h = [| 0x67452301; 0xEFCDAB89; 0x98BADCFE; 0x10325476; 0xC3D2E1F0 |] in
  let w = Array.make 80 0 in
  for blk = 0 to (Bytes.length b / 64) - 1 do
    for t = 0 to 15 do w.(t) <- get32 b ((blk * 64) + (4 * t)) done;
    for t = 16 to 79 do w.(t) <- rotl (w.(t - 3) lxor w.(t - 8) lxor w.(t - 14) lxor w.(t - 16)) 1 done;
    let a = ref h.(0) and bb = ref h.(1) and c = ref h.(2) and d = ref h.(3) and e = ref h.(4) in
    for t = 0 to 79 do
      let f, k =
        if t < 20 then (!bb land !c) lor (lnot !bb land m32 land !d), 0x5A827999
        else if t < 40 then !bb lxor !c lxor !d, 0x6ED9EBA1
        else if t < 60 then (!bb land !c) lor (!bb land !d) lor (!c land !d), 0x8F1BBCDC
        else !bb lxor !c lxor !d, 0xCA62C1D6
      in
      let tmp = (rotl !a 5 + f + !e + k + w.(t)) land m32 in
      e := !d; d := !c; c := rotl !bb 30; bb := !a; a := tmp
    done;
    h.(0) <- (h.(0) + !a) land m32; h.(1) <- (h.(1) + !bb) land m32; h.(2) <- (h.(2) + !c) land m32;
    h.(3) <- (h.(3) + !d) land m32; h.(4) <- (h.(4) + !e) land m32
  done;
  hex (out32 h)

let k256 =
  [| 0x428a2f98; 0x71374491; 0xb5c0fbcf; 0xe9b5dba5; 0x3956c25b; 0x59f111f1; 0x923f82a4; 0xab1c5ed5; 0xd807aa98; 0x12835b01;
     0x243185be; 0x550c7dc3; 0x72be5d74; 0x80deb1fe; 0x9bdc06a7; 0xc19bf174; 0xe49b69c1; 0xefbe4786; 0x0fc19dc6; 0x240ca1cc;
     0x2de92c6f; 0x4a7484aa; 0x5cb0a9dc; 0x76f988da; 0x983e5152; 0xa831c66d; 0xb00327c8; 0xbf597fc7; 0xc6e00bf3; 0xd5a79147;
     0x06ca6351; 0x14292967; 0x27b70a85; 0x2e1b2138; 0x4d2c6dfc; 0x53380d13; 0x650a7354; 0x766a0abb; 0x81c2c92e; 0x92722c85;
     0xa2bfe8a1; 0xa81a664b; 0xc24b8b70; 0xc76c51a3; 0xd192e819; 0xd6990624; 0xf40e3585; 0x106aa070; 0x19a4c116; 0x1e376c08;
     0x2748774c; 0x34b0bcb5; 0x391c0cb3; 0x4ed8aa4a; 0x5b9cca4f; 0x682e6ff3; 0x748f82ee; 0x78a5636f; 0x84c87814; 0x8cc70208;
     0x90befffa; 0xa4506ceb; 0xbef9a3f7; 0xc67178f2 |]

let sha256 s =
  let b = pad s 64 8 in
  let h = [| 0x6a09e667; 0xbb67ae85; 0x3c6ef372; 0xa54ff53a; 0x510e527f; 0x9b05688c; 0x1f83d9ab; 0x5be0cd19 |] in
  let w = Array.make 64 0 in
  for blk = 0 to (Bytes.length b / 64) - 1 do
    for t = 0 to 15 do w.(t) <- get32 b ((blk * 64) + (4 * t)) done;
    for t = 16 to 63 do
      let s0 = rotr w.(t - 15) 7 lxor rotr w.(t - 15) 18 lxor (w.(t - 15) lsr 3) in
      let s1 = rotr w.(t - 2) 17 lxor rotr w.(t - 2) 19 lxor (w.(t - 2) lsr 10) in
      w.(t) <- (w.(t - 16) + s0 + w.(t - 7) + s1) land m32
    done;
    let v = Array.copy h in
    for t = 0 to 63 do
      let a = v.(0) and bb = v.(1) and c = v.(2) and d = v.(3) and e = v.(4) and f = v.(5) and g = v.(6) and hh = v.(7) in
      let s1 = rotr e 6 lxor rotr e 11 lxor rotr e 25 in
      let ch = (e land f) lxor (lnot e land m32 land g) in
      let t1 = (hh + s1 + ch + k256.(t) + w.(t)) land m32 in
      let s0 = rotr a 2 lxor rotr a 13 lxor rotr a 22 in
      let maj = (a land bb) lxor (a land c) lxor (bb land c) in
      let t2 = (s0 + maj) land m32 in
      v.(7) <- g; v.(6) <- f; v.(5) <- e; v.(4) <- (d + t1) land m32; v.(3) <- c; v.(2) <- bb; v.(1) <- a; v.(0) <- (t1 + t2) land m32
    done;
    for i = 0 to 7 do h.(i) <- (h.(i) + v.(i)) land m32 done
  done;
  hex (out32 h)

let k512 =
  Array.map Int64.of_string
    [| "0x428a2f98d728ae22"; "0x7137449123ef65cd"; "0xb5c0fbcfec4d3b2f"; "0xe9b5dba58189dbbc"; "0x3956c25bf348b538"; "0x59f111f1b605d019";
       "0x923f82a4af194f9b"; "0xab1c5ed5da6d8118"; "0xd807aa98a3030242"; "0x12835b0145706fbe"; "0x243185be4ee4b28c"; "0x550c7dc3d5ffb4e2";
       "0x72be5d74f27b896f"; "0x80deb1fe3b1696b1"; "0x9bdc06a725c71235"; "0xc19bf174cf692694"; "0xe49b69c19ef14ad2"; "0xefbe4786384f25e3";
       "0x0fc19dc68b8cd5b5"; "0x240ca1cc77ac9c65"; "0x2de92c6f592b0275"; "0x4a7484aa6ea6e483"; "0x5cb0a9dcbd41fbd4"; "0x76f988da831153b5";
       "0x983e5152ee66dfab"; "0xa831c66d2db43210"; "0xb00327c898fb213f"; "0xbf597fc7beef0ee4"; "0xc6e00bf33da88fc2"; "0xd5a79147930aa725";
       "0x06ca6351e003826f"; "0x142929670a0e6e70"; "0x27b70a8546d22ffc"; "0x2e1b21385c26c926"; "0x4d2c6dfc5ac42aed"; "0x53380d139d95b3df";
       "0x650a73548baf63de"; "0x766a0abb3c77b2a8"; "0x81c2c92e47edaee6"; "0x92722c851482353b"; "0xa2bfe8a14cf10364"; "0xa81a664bbc423001";
       "0xc24b8b70d0f89791"; "0xc76c51a30654be30"; "0xd192e819d6ef5218"; "0xd69906245565a910"; "0xf40e35855771202a"; "0x106aa07032bbd1b8";
       "0x19a4c116b8d2d0c8"; "0x1e376c085141ab53"; "0x2748774cdf8eeb99"; "0x34b0bcb5e19b48a8"; "0x391c0cb3c5c95a63"; "0x4ed8aa4ae3418acb";
       "0x5b9cca4f7763e373"; "0x682e6ff3d6b2b8a3"; "0x748f82ee5defb2fc"; "0x78a5636f43172f60"; "0x84c87814a1f0ab72"; "0x8cc702081a6439ec";
       "0x90befffa23631e28"; "0xa4506cebde82bde9"; "0xbef9a3f7b2c67915"; "0xc67178f2e372532b"; "0xca273eceea26619c"; "0xd186b8c721c0c207";
       "0xeada7dd6cde0eb1e"; "0xf57d4f7fee6ed178"; "0x06f067aa72176fba"; "0x0a637dc5a2c898a6"; "0x113f9804bef90dae"; "0x1b710b35131c471b";
       "0x28db77f523047d84"; "0x32caab7b40c72493"; "0x3c9ebe0a15c9bebc"; "0x431d67c49c100d4c"; "0x4cc5d4becb3e42b6"; "0x597f299cfc657e2a";
       "0x5fcb6fab3ad6faec"; "0x6c44198c4a475817" |]

let sha512_gen iv outwords s =
  let b = pad s 128 16 in
  let open Int64 in
  let h = Array.map of_string iv in
  let w = Array.make 80 0L in
  let rotr x k = logor (shift_right_logical x k) (shift_left x (64 - k)) in
  let get64 o = let r = ref 0L in for i = 0 to 7 do r := logor (shift_left !r 8) (of_int (Char.code (Bytes.get b (o + i)))) done; !r in
  for blk = 0 to (Bytes.length b / 128) - 1 do
    for t = 0 to 15 do w.(t) <- get64 ((blk * 128) + (8 * t)) done;
    for t = 16 to 79 do
      let s0 = logxor (logxor (rotr w.(t - 15) 1) (rotr w.(t - 15) 8)) (shift_right_logical w.(t - 15) 7) in
      let s1 = logxor (logxor (rotr w.(t - 2) 19) (rotr w.(t - 2) 61)) (shift_right_logical w.(t - 2) 6) in
      w.(t) <- add (add w.(t - 16) s0) (add w.(t - 7) s1)
    done;
    let v = Array.copy h in
    for t = 0 to 79 do
      let a = v.(0) and bb = v.(1) and c = v.(2) and d = v.(3) and e = v.(4) and f = v.(5) and g = v.(6) and hh = v.(7) in
      let s1 = logxor (logxor (rotr e 14) (rotr e 18)) (rotr e 41) in
      let ch = logxor (logand e f) (logand (lognot e) g) in
      let t1 = add (add (add hh s1) (add ch k512.(t))) w.(t) in
      let s0 = logxor (logxor (rotr a 28) (rotr a 34)) (rotr a 39) in
      let maj = logxor (logxor (logand a bb) (logand a c)) (logand bb c) in
      let t2 = add s0 maj in
      v.(7) <- g; v.(6) <- f; v.(5) <- e; v.(4) <- add d t1; v.(3) <- c; v.(2) <- bb; v.(1) <- a; v.(0) <- add t1 t2
    done;
    for i = 0 to 7 do h.(i) <- add h.(i) v.(i) done
  done;
  String.concat "" (List.init outwords (fun i -> Printf.sprintf "%016Lx" h.(i)))

let sha512 =
  sha512_gen
    [| "0x6a09e667f3bcc908"; "0xbb67ae8584caa73b"; "0x3c6ef372fe94f82b"; "0xa54ff53a5f1d36f1"; "0x510e527fade682d1"; "0x9b05688c2b3e6c1f";
       "0x1f83d9abfb41bd6b"; "0x5be0cd19137e2179" |]
    8

let sha384 =
  sha512_gen
    [| "0xcbbb9d5dc1059ed8"; "0x629a292a367cd507"; "0x9159015a3070dd17"; "0x152fecd8f70e5939"; "0x67332667ffc00b31"; "0x8eb44a8768581511";
       "0xdb0c2e0d64f98fa7"; "0x47b5481dbefa4fa4" |]
    6

let md5 s = Digest.to_hex (Digest.string s)
