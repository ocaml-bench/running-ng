(* adapter.ml — converts a legacy running-ng run directory into data-contract
   artifacts (Schema.Contract):

     adapter <legacy-run-dir> <out-dir> [--config <json>]
       -> <out-dir>/manifest.json                (Contract.manifest)
       -> <out-dir>/measurements/{olly,perf}.ndjson
       -> <out-dir>/../experiment.yml            (Contract.experiment, if the run has one)

   This is the one place that knows running-ng's legacy on-disk layout
   (filenames + raw olly_/perf_ sidecars). Everything else about the run comes
   from its config: runbms.yml in the run dir, or the same config already
   resolved to JSON (--config, written by `running adapt`, which handles YAML
   anchors). Runs whose config sets schema_version emit the contract natively
   and do not need this.

   `adapter --schema-version` prints the contract version it was built against,
   so running-ng can tell when the installed bench-contract is newer.

   Output is stamped with provenance (manifest._produced_by) and validated with
   the ingestor's own checks before anything is written. *)

open Schema
module U = Yojson.Safe.Util

let adapter_version = "adapter 0.2 (from legacy)"

(* ------------------------------------------------------------------ *)
(* Small string helpers                                                 *)
(* ------------------------------------------------------------------ *)

let starts_with pfx s =
  String.length s >= String.length pfx && String.sub s 0 (String.length pfx) = pfx

let ends_with sfx s =
  let ls = String.length s and lf = String.length sfx in
  ls >= lf && String.sub s (ls - lf) lf = sfx

let strip_prefix pfx s = String.sub s (String.length pfx) (String.length s - String.length pfx)

let contains_sub s sub =
  let ls = String.length s and lb = String.length sub in
  let rec go i =
    if i + lb > ls then false
    else if String.sub s i lb = sub then true
    else go (i + 1)
  in
  lb = 0 || go 0

let ( let* ) = Result.bind

(* ------------------------------------------------------------------ *)
(* The run config (runbms.yml) as JSON                                  *)
(* ------------------------------------------------------------------ *)

type run_config = (string * Yojson.Safe.t) list

let rec yaml_to_json (y : Yaml.value) : Yojson.Safe.t =
  match y with
  | `Null -> `Null
  | `Bool b -> `Bool b
  | `Float f when Float.is_integer f && Float.abs f < 1e15 -> `Int (int_of_float f)
  | `Float f -> `Float f
  | `String s -> `String s
  | `A l -> `List (List.map yaml_to_json l)
  | `O l -> `Assoc (List.map (fun (k, v) -> (k, yaml_to_json v)) l)

let rec json_to_yaml (j : Yojson.Safe.t) : Yaml.value =
  match j with
  | `Null -> `Null
  | `Bool b -> `Bool b
  | `Int i -> `Float (float_of_int i)
  | `Intlit s -> `String s
  | `Float f -> `Float f
  | `String s -> `String s
  | `List l -> `A (List.map json_to_yaml l)
  | `Assoc l -> `O (List.map (fun (k, v) -> (k, json_to_yaml v)) l)

let read_file path = In_channel.with_open_bin path In_channel.input_all

let fields = function `Assoc l -> l | _ -> []
let section (rc : run_config) k = fields (Option.value (List.assoc_opt k rc) ~default:`Null)
let str_field k l = match List.assoc_opt k l with Some (`String s) -> Some s | _ -> None

let str_list_field k l =
  match List.assoc_opt k l with
  | Some (`List l) -> List.filter_map (function `String s -> Some s | _ -> None) l
  | _ -> []

let read_run_config ?config dir : run_config =
  match config with
  | Some path -> fields (Yojson.Safe.from_file path)
  | None -> (
      let path = Filename.concat dir "runbms.yml" in
      if not (Sys.file_exists path) then []
      else
        match Yaml.of_string (read_file path) with
        | Ok y -> fields (yaml_to_json y)
        | Error (`Msg e) ->
            Printf.eprintf
              "WARN: could not parse %s (%s); falling back to filename identity. \
               Use `running adapt` (resolves YAML anchors via PyYAML) for authoritative identity.\n%!"
              path e;
            [])

(* ------------------------------------------------------------------ *)
(* Runtimes. Identity comes from the run config, keyed by the runtime   *)
(* name; options are the raw configure_args, the same source a native   *)
(* runner reads, so config_ids match across adapter and native. A name  *)
(* missing from the config falls back to what its spelling tells.       *)
(* ------------------------------------------------------------------ *)

let known_flag_suffixes = [ "fp-flambda"; "flambda"; "fp" ]

let flags_of_name s =
  let s =
    if starts_with "ocaml-" s then strip_prefix "ocaml-" s
    else if starts_with "oxcaml-" s then strip_prefix "oxcaml-" s
    else s
  in
  match List.find_opt (fun suf -> ends_with ("-" ^ suf) s) known_flag_suffixes with
  | Some suf -> List.map (function "fp" -> "frame-pointers" | o -> o) (String.split_on_char '-' suf)
  | None -> []

let infer_kind runtime_name =
  let s = String.lowercase_ascii runtime_name in
  if contains_sub s "oxcaml" then "OxCaml" else if contains_sub s "mmtk" then "OCamlMMTk" else "OCaml"

let runtime_spec rc name = Option.map fields (List.assoc_opt name (section rc "runtimes"))

(* Without an explicit version (commit-based runtimes), the version is the
   runtime name, as in the native emitter and the comparison selectors. *)
let runtime_of rc name : Contract.runtime =
  match runtime_spec rc name with
  | Some f ->
      {
        kind = Option.value (str_field "type" f) ~default:"OCaml";
        version = Option.value (str_field "version" f) ~default:name;
        commit = (match str_field "commit" f with Some c -> Some c | None -> str_field "hash" f);
        options = str_list_field "configure_args" f;
      }
  | None -> { kind = infer_kind name; version = name; commit = None; options = flags_of_name name }

(* ------------------------------------------------------------------ *)
(* Modifier tokens: `name` or `name-value`                              *)
(* ------------------------------------------------------------------ *)

let token_name tok = match String.index_opt tok '-' with Some i -> String.sub tok 0 i | None -> tok

let token_arg tok =
  match String.index_opt tok '-' with
  | Some i -> Some (String.sub tok (i + 1) (String.length tok - i - 1))
  | None -> None

let modifier_spec rc tok = Option.map fields (List.assoc_opt (token_name tok) (section rc "modifiers"))

(* Runs older than the measurement_only flag left it unset on observers, the
   types native emission warns about; perf_grp* is an observer even when the
   run's config is missing. *)
let observer_types = [ "PerfAndOllyAttach"; "MemtraceAttach"; "CpuPin"; "Companion" ]

let measurement_only rc tok =
  match modifier_spec rc tok with
  | Some f -> (
      match List.assoc_opt "measurement_only" f with
      | Some (`Bool b) -> b
      | _ -> List.mem (Option.value (str_field "type" f) ~default:"") observer_types)
  | None -> starts_with "perf_grp" tok

let number_of_string s =
  match int_of_string_opt s with
  | Some i -> Some (`Int i)
  | None -> Option.map (fun f -> `Float f) (float_of_string_opt s)

(* ------------------------------------------------------------------ *)
(* Filename metadata (the quarantined legacy knowledge)                 *)
(*   <bench>.<hfac>.<size>.<runtime…>.<mod…>.<suite>                     *)
(* Runtime names may contain dots, so the runtime is the longest prefix *)
(* the config knows, or else everything before the first perf_grp.     *)
(* ------------------------------------------------------------------ *)

type meta = { benchmark : string; suite : string; runtime_name : string; tokens : string list }

let parse_meta known base : meta option =
  match String.split_on_char '.' base with
  | bench :: _hfac :: _size :: rest when rest <> [] ->
      let arr = Array.of_list rest in
      let n = Array.length arr in
      let prefix i = String.concat "." (Array.to_list (Array.sub arr 0 i)) in
      let rec longest_known i = if i < 1 then None else if List.mem (prefix i) known then Some i else longest_known (i - 1) in
      let runtime_hi =
        match longest_known (n - 1) with
        | Some i -> i
        | None ->
            let p = ref (-1) in
            Array.iteri (fun i t -> if !p < 0 && starts_with "perf_grp" t then p := i) arr;
            if !p >= 1 then !p else 1
      in
      let tokens = if n - 1 > runtime_hi then Array.to_list (Array.sub arr runtime_hi (n - 1 - runtime_hi)) else [] in
      Some { benchmark = bench; suite = arr.(n - 1); runtime_name = prefix runtime_hi; tokens }
  | _ -> None

(* ------------------------------------------------------------------ *)
(* Dimensions (docs/EXPERIMENTS.md in the contract repo). A run whose   *)
(* config declares experiment.dimensions gets each config's values from *)
(* its runtime's `dimensions:` and its modifiers' `dimension:`. Without *)
(* declarations, they are derived as for older runs: registered         *)
(* modifiers give their canonical dimension, any other one its own name.*)
(* ------------------------------------------------------------------ *)

let experiment_block rc = match List.assoc_opt "experiment" rc with Some (`Assoc l) -> Some l | _ -> None

let declared_dimensions rc : (Contract.dimension_decl list, string) result =
  match Option.bind (experiment_block rc) (List.assoc_opt "dimensions") with
  | None -> Ok []
  | Some (`Assoc ds) ->
      List.fold_left
        (fun acc (name, spec) ->
          let* acc = acc in
          match Contract.dimension_decl_of_yojson (`Assoc (("name", `String name) :: fields spec)) with
          | Ok d -> Ok (acc @ [ d ])
          | Error e -> Error (Printf.sprintf "dimension %s: %s" name e))
        (Ok []) ds
  | Some _ -> Error "experiment.dimensions must be a map from name to declaration"

let dedup_keep_first (l : (string * 'a) list) : (string * 'a) list =
  let seen = Hashtbl.create 8 in
  List.filter (fun (k, _) -> if Hashtbl.mem seen k then false else (Hashtbl.add seen k (); true)) l

let derived_dimensions identity : Contract.dimensions =
  List.filter_map
    (fun tok ->
      let value = match token_arg tok with
        | Some a -> Some (Option.value (number_of_string a) ~default:(`String a))
        | None -> None in
      match List.assoc_opt (token_name tok) Registry.dimension_of_modifier with
      | Some (dim, _) -> Option.map (fun v -> (dim, v)) value
      | None -> Some (token_name tok, Option.value value ~default:(`Bool true)))
    identity
  |> dedup_keep_first

(* (dimension, value, what gave it) for one config, before rule 4. *)
let references rc decls runtime_name identity =
  let decl source d =
    match List.find_opt (fun (x : Contract.dimension_decl) -> x.name = d) decls with
    | Some x -> Ok x
    | None -> Error (Printf.sprintf "%s: dimension %s is not declared" source d)
  in
  let checked source (d : Contract.dimension_decl) v =
    match Resolve.check_value d v with
    | Ok () -> Ok [ (d.name, v, source) ]
    | Error e -> Error (Printf.sprintf "%s: %s" source e)
  in
  let from_runtime =
    let source = "runtime " ^ runtime_name in
    List.fold_left
      (fun acc (d, v) ->
        let* acc = acc in
        let* x = decl source d in
        let* r = checked source x v in
        Ok (acc @ r))
      (Ok [])
      (fields (Option.value (Option.bind (runtime_spec rc runtime_name) (List.assoc_opt "dimensions")) ~default:`Null))
  in
  let rec from_token tok =
    let source = "modifier " ^ tok in
    match modifier_spec rc tok with
    | None -> Ok []
    | Some spec ->
        let* own =
          match str_field "dimension" spec with
          | None -> Ok []
          | Some d -> (
              let* x = decl source d in
              match x.kind with
              | "categorical" ->
                  let v = match List.assoc_opt "value" spec with
                    | Some v -> Resolve.value_to_string v
                    | None -> token_name tok in
                  checked source x (`String v)
              | "boolean" -> checked source x (`Bool true)
              | _ -> (
                  match token_arg tok with
                  | None -> Error (Printf.sprintf "%s: numeric dimension %s needs a value (%s-<n>)" source d tok)
                  | Some a -> (
                      match number_of_string a with
                      | Some v -> checked source x v
                      | None -> Error (Printf.sprintf "%s: %S is not a number" source a))))
        in
        let members =
          if str_field "type" spec = Some "ModifierSet" then
            String.split_on_char '|' (Option.value (str_field "val" spec) ~default:"")
            |> List.filter (( <> ) "")
          else []
        in
        List.fold_left
          (fun acc m -> let* acc = acc in let* r = from_token m in Ok (acc @ r))
          (Ok own) members
  in
  let* rt = from_runtime in
  List.fold_left (fun acc tok -> let* acc = acc in let* r = from_token tok in Ok (acc @ r)) (Ok rt) identity

let declared_values rc decls runtime_name identity : (Contract.dimensions, string) result =
  let* refs = references rc decls runtime_name identity in
  List.fold_left
    (fun acc (d, v, source) ->
      let* acc = acc in
      match List.find_opt (fun (d', _, _) -> d' = d) acc with
      | Some (_, v', _) when Resolve.value_equal v v' -> Ok acc
      | Some (_, v', source') ->
          Error
            (Printf.sprintf "%s gives %s = %s, but %s gives %s" source d (Resolve.value_to_string v) source'
               (Resolve.value_to_string v'))
      | None -> Ok (acc @ [ (d, v, source) ]))
    (Ok []) refs
  |> Result.map (List.map (fun (d, v, _) -> (d, v)))

(* Rule 6: a declared dimension that no runtime or modifier references. *)
let unreferenced rc (decls : Contract.dimension_decl list) =
  let referenced =
    List.concat_map (fun (_, spec) -> List.map fst (fields (Option.value (List.assoc_opt "dimensions" (fields spec)) ~default:`Null)))
      (section rc "runtimes")
    @ List.filter_map (fun (_, spec) -> str_field "dimension" (fields spec)) (section rc "modifiers")
  in
  List.filter_map
    (fun (d : Contract.dimension_decl) -> if List.mem d.name referenced then None else Some d.name)
    decls

(* ------------------------------------------------------------------ *)
(* Configs                                                              *)
(* ------------------------------------------------------------------ *)

let config_of rc decls runtime_name tokens : (Contract.config_descriptor, string) result =
  let runtime = runtime_of rc runtime_name in
  let identity = List.filter (fun t -> not (measurement_only rc t)) tokens in
  let* dimensions =
    if decls = [] then Ok (derived_dimensions identity)
    else
      Result.map_error
        (fun e -> Printf.sprintf "config %s: %s" (String.concat "|" (runtime_name :: tokens)) e)
        (declared_values rc decls runtime_name identity)
  in
  Ok
    Contract.
      {
        config_id = Registry.canonical_config_id runtime identity;
        runtime;
        modifiers = identity;
        dimensions;
        tools = [ "perf"; "olly" ];
        runtime_name = Some runtime_name;
        all_modifiers = tokens;
      }

(* ------------------------------------------------------------------ *)
(* Comparisons (deprecated in favour of experiment views): a/b blocks   *)
(* -> inter-runtime comparisons, as the native emitter maps them.       *)
(* ------------------------------------------------------------------ *)

(* `runtime.options` is pinned ALWAYS, even when empty: a stock build has
   options=[] and must not be matched by its own same-version variants (fp /
   flambda), whose selectors carry non-empty options. *)
let runtime_selector rc name : Contract.selector =
  match runtime_spec rc name with
  | Some _ ->
      let rt = runtime_of rc name in
      [ ("runtime.version", `String rt.version); ("runtime.options", `List (List.map (fun o -> `String o) rt.options)) ]
      @ (match rt.commit with Some c -> [ ("runtime.commit", `String c) ] | None -> [])
  | None -> [ ("runtime.version", `String name); ("runtime.options", `List []) ]

let comp_names = function
  | `String s -> [ s ]
  | `List l -> List.filter_map (function `String s -> Some s | _ -> None) l
  | _ -> []

let map_comparisons rc : Contract.comparison list =
  let blocks = match List.assoc_opt "comparisons" rc with Some (`List l) -> l | _ -> [] in
  List.concat_map
    (fun block ->
      let f = fields block in
      match (List.assoc_opt "a" f, List.assoc_opt "b" f) with
      | Some a, Some b ->
          List.map
            (fun base ->
              Contract.
                {
                  kind = "inter";
                  label = str_field "label" f;
                  over = Some (`String "runtime");
                  mode = Some (Option.value (str_field "mode" f) ~default:"pairwise");
                  baseline = Some (runtime_selector rc base);
                  variants = Some (List.map (runtime_selector rc) (comp_names b));
                  fix = None;
                  baseline_at = None;
                })
            (comp_names a)
      | _ -> [])
    blocks

(* ------------------------------------------------------------------ *)
(* Sidecar reading                                                      *)
(* ------------------------------------------------------------------ *)

(* Reads plain or gzipped NDJSON. .gz is decompressed via `gunzip -c` (avoids a
   zlib/camlzip dependency); other people's logs may ship compressed. *)
let read_lines path =
  let gz = ends_with ".gz" path in
  let ic = if gz then Unix.open_process_in (Printf.sprintf "gunzip -c -- %s" (Filename.quote path)) else open_in path in
  let close () = if gz then ignore (Unix.close_process_in ic) else close_in ic in
  let rec loop acc =
    match input_line ic with
    | line -> loop (if String.trim line = "" then acc else line :: acc)
    | exception End_of_file -> close (); List.rev acc
  in
  loop []

let json_lines path =
  try List.filter_map (fun l -> try Some (Yojson.Safe.from_string l) with _ -> None) (read_lines path)
  with _ -> []

let fnum = function
  | `Int i -> Some (float_of_int i)
  | `Float f -> Some f
  | `Intlit s | `String s -> (try Some (float_of_string s) with _ -> None)
  | _ -> None

let get j k = try U.member k j with _ -> `Null

let rec dotted j = function
  | [] -> Some j
  | k :: rest -> (
      match j with
      | `Assoc l -> ( match List.assoc_opt k l with Some v -> dotted v rest | None -> None)
      | _ -> None)

let path_num j key = match dotted j (String.split_on_char '.' key) with Some v -> fnum v | None -> None

(* ------------------------------------------------------------------ *)
(* Metric normalization (via the registry)                              *)
(* ------------------------------------------------------------------ *)

let make_metric name value : Contract.metric option =
  match List.assoc_opt name Registry.metric_catalog with
  | Some (unit_, layer, source) -> Some Contract.{ name; value; unit_; source; layer; invalid = None }
  | None -> None

let warned = Hashtbl.create 4

let olly_version_ok olly =
  match get olly "version" with
  | `Int v ->
      if Registry.olly_output_version_supported |> List.mem v then true
      else begin
        if not (Hashtbl.mem warned v) then begin
          Hashtbl.add warned v ();
          Printf.eprintf
            "WARN: olly output version %d not in supported set %s — metrics may be misparsed (registry.ml)\n%!"
            v
            (String.concat "," (List.map string_of_int Registry.olly_output_version_supported))
        end;
        false
      end
  | _ -> true

(* olly says whether its event stream was complete; older olly does not, and
   then a non-positive wall time is the sign of lost events. *)
let olly_unreliable olly =
  match get olly "stats_reliable" with
  | `Bool false -> Some "olly: stats_reliable is false (runtime events lost)"
  | `Bool true -> None
  | _ -> (
      match path_num olly "wall_time" with
      | Some w when w <= 0. -> Some "olly: non-positive wall time (runtime events lost)"
      | _ -> None)

(* A metric this runtime release is known to report wrongly (registry.ml). *)
let runtime_bug (rt : Contract.runtime) name =
  if rt.kind <> "OCaml" then None
  else
    List.find_map
      (fun (v, ms, why) -> if v = rt.version && List.mem name ms then Some why else None)
      Registry.runtime_metric_bugs

let olly_metrics (rt : Contract.runtime) olly =
  let _ = olly_version_ok olly in
  let unreliable = olly_unreliable olly in
  List.filter_map
    (fun (path, name) ->
      match path_num olly path with
      | Some v ->
          let invalid = match unreliable with Some _ -> unreliable | None -> runtime_bug rt name in
          Option.map (fun (m : Contract.metric) -> { m with invalid }) (make_metric name v)
      | None -> None)
    Registry.olly_field_map

(* perf reports time counters in the unit it names: msec since perf 6.x, ns
   with an empty unit before. The catalog's time metrics are in ns. *)
let to_ns = [ ("", 1.); ("ns", 1.); ("nsec", 1.); ("us", 1e3); ("usec", 1e3); ("ms", 1e6); ("msec", 1e6); ("s", 1e9); ("sec", 1e9) ]

let perf_value name e =
  match fnum (get e "counter-value") with
  | None -> None
  | Some v -> (
      match List.assoc_opt name Registry.metric_catalog with
      | Some ("ns", _, _) -> (
          let u = match get e "unit" with `String u -> String.lowercase_ascii (String.trim u) | _ -> "" in
          match List.assoc_opt u to_ns with Some k -> Some (v *. k) | None -> None)
      | _ -> Some v)

let perf_metrics perf =
  match perf with
  | `List entries ->
      List.filter_map
        (fun e ->
          match get e "event" with
          | `String ev -> (
              match List.assoc_opt ev Registry.perf_event_map with
              | Some name -> Option.bind (perf_value name e) (make_metric name)
              | None -> None)
          | _ -> None)
        entries
  | _ -> []

(* ------------------------------------------------------------------ *)
(* Load a legacy run dir -> measurements + distinct configs/benchmarks *)
(* ------------------------------------------------------------------ *)

let run_id_of_dir dir =
  Filename.basename (if ends_with "/" dir then String.sub dir 0 (String.length dir - 1) else dir)

let fail msgs =
  List.iter (Printf.eprintf "ERROR: %s\n%!") msgs;
  Printf.eprintf "FATAL: %d error(s); not writing\n%!" (List.length msgs);
  exit 1

(* builds.json (written by runbms beside the sidecars) names configs by their
   config string, runtime|modifier|... *)
let load_builds dir config_for configs benches : Contract.build list =
  let path = Filename.concat dir "builds.json" in
  if not (Sys.file_exists path) then []
  else
    List.filter_map
      (fun row ->
        let f = fields row in
        let s k = str_field k f in
        match (s "benchmark", s "suite", s "config", s "runtime_build") with
        | Some name, Some suite, Some cfg, Some runtime_build -> (
            match String.split_on_char '|' cfg with
            | rt :: tokens -> (
                match config_for rt tokens with
                | Ok (c : Contract.config_descriptor)
                  when Hashtbl.mem configs c.config_id && Hashtbl.mem benches (name, suite) ->
                    Some
                      Contract.
                        {
                          benchmark = { name; suite; tags = [] };
                          config = { config_id = c.config_id };
                          runtime_build;
                          source = s "source";
                          commit = s "commit";
                          dirty = s "dirty";
                          content = s "content";
                        }
                | _ -> None)
            | [] -> None)
        | _ -> None)
      (match List.assoc_opt "builds" (fields (Yojson.Safe.from_file path)) with Some (`List l) -> l | _ -> [])

(* Legacy sidecars record no exit status, so crashed invocations are found in
   the run log: one "-----" section per invocation, the program's output, then
   "*****" and the companion JSON. An invocation crashed if its output has
   OCaml's "Fatal error:", or if olly's wall time is non-positive and it used
   under a tenth of the log's median CPU time. Native emission drops these. *)
let crashed_invocations dir files base olly_recs =
  match List.find_opt (fun f -> List.mem f files) [ base ^ ".log"; base ^ ".log.gz" ] with
  | None -> fun _ -> false
  | Some log ->
      let sections = ref [] and fatal = ref false and json = ref None in
      let close () = (match !json with Some j -> sections := (!fatal, String.concat "\n" (List.rev j)) :: !sections | None -> ()) in
      List.iter
        (fun l ->
          if l = "-----" then (close (); fatal := false; json := None)
          else if l = "*****" then json := Some []
          else
            match !json with
            | Some j when j = [] || List.hd j <> "}" -> json := Some (l :: j)
            | Some _ -> ()
            | None -> if starts_with "Fatal error:" l then fatal := true)
        (read_lines (Filename.concat dir log));
      close ();
      let sections = Array.of_list (List.rev !sections) in
      let cpu (_, j) =
        try
          let r = get (Yojson.Safe.from_string j) "rusage" in
          match (fnum (get r "user_time"), fnum (get r "system_time")) with Some u, Some s -> Some (u +. s) | _ -> None
        with _ -> None
      in
      let cpus = Array.to_list sections |> List.filter_map cpu |> List.sort compare in
      let median = match cpus with [] -> None | l -> Some (List.nth l (List.length l / 2)) in
      fun i ->
        i < Array.length sections
        && (fst sections.(i)
           ||
           match (path_num (List.nth olly_recs i) "wall_time", cpu sections.(i), median) with
           | Some w, Some c, Some m -> w <= 0. && c < 0.1 *. m
           | _ -> false)

let load rc decls dir =
  let run_id = run_id_of_dir dir in
  let known = List.map fst (section rc "runtimes") in
  let cache = Hashtbl.create 16 in
  let config_for rt tokens =
    let key = String.concat "|" (rt :: tokens) in
    match Hashtbl.find_opt cache key with
    | Some r -> r
    | None -> let r = config_of rc decls rt tokens in Hashtbl.add cache key r; r
  in
  let files = Sys.readdir dir |> Array.to_list |> List.sort compare in
  let ollys =
    List.filter
      (fun f -> starts_with "olly_" f && (ends_with ".json" f || ends_with ".json.gz" f))
      files
  in
  let measurements = ref [] in
  let dropped = ref 0 in
  let errors = ref [] in
  let configs = Hashtbl.create 16 in
  let benches = Hashtbl.create 16 in
  List.iter
    (fun olly_file ->
      let base = strip_prefix "olly_" olly_file in
      let base =
        if ends_with ".json.gz" base then String.sub base 0 (String.length base - String.length ".json.gz")
        else String.sub base 0 (String.length base - String.length ".json")
      in
      match parse_meta known base with
      | None ->
          (* fail loud: a sidecar we can't place is reported, never silently dropped *)
          Printf.eprintf "WARN: skipping %s — filename did not parse to contract metadata\n%!" olly_file
      | Some meta -> (
          match config_for meta.runtime_name meta.tokens with
          | Error e -> if not (List.mem e !errors) then errors := e :: !errors
          | Ok cfg ->
          if not (Hashtbl.mem configs cfg.config_id) then Hashtbl.add configs cfg.config_id cfg;
          if not (Hashtbl.mem benches (meta.benchmark, meta.suite)) then
            Hashtbl.add benches (meta.benchmark, meta.suite)
              Contract.{ name = meta.benchmark; suite = meta.suite; tags = [] };
          let olly_recs = json_lines (Filename.concat dir olly_file) in
          (* perf sidecar may be plain or gzipped *)
          let perf_json = "perf_" ^ base ^ ".json" in
          let perf_gz = perf_json ^ ".gz" in
          let perf_file =
            if List.mem perf_json files then Some perf_json
            else if List.mem perf_gz files then Some perf_gz
            else None
          in
          let perf_recs =
            match perf_file with Some pf -> json_lines (Filename.concat dir pf) | None -> []
          in
          let n =
            if perf_recs = [] then List.length olly_recs
            else min (List.length olly_recs) (List.length perf_recs)
          in
          let crashed = crashed_invocations dir files base olly_recs in
          for i = 0 to n - 1 do
            if crashed i then incr dropped else begin
            let olly = List.nth olly_recs i in
            let perf = if i < List.length perf_recs then List.nth perf_recs i else `Null in
            let m =
              Contract.
                {
                  schema_version = Contract.schema_version;
                  run_id;
                  benchmark = { name = meta.benchmark; suite = meta.suite; tags = [] };
                  config = { config_id = cfg.config_id };
                  invocation = i;
                  metrics = olly_metrics cfg.runtime olly @ perf_metrics perf;
                  raw_ref =
                    ("olly", Printf.sprintf "%s#L%d" olly_file (i + 1))
                    :: (match perf_file with
                       | Some pf -> [ ("perf", Printf.sprintf "%s#L%d" pf (i + 1)) ]
                       | None -> []);
                }
            in
            measurements := m :: !measurements
            end
          done))
    ollys;
  if !dropped > 0 then Printf.eprintf "adapter: dropped %d crashed invocation(s)\n%!" !dropped;
  if !errors <> [] then fail (List.rev !errors);
  let builds = load_builds dir config_for configs benches in
  let measurements = List.rev !measurements in
  let configs = Hashtbl.fold (fun _ v acc -> v :: acc) configs [] in
  let benches = Hashtbl.fold (fun _ v acc -> v :: acc) benches [] in
  (run_id, measurements, configs, benches, builds)

(* ------------------------------------------------------------------ *)
(* Manifest                                                             *)
(* ------------------------------------------------------------------ *)

let iso_of_run_id run_id =
  match String.split_on_char '-' run_id with
  | _host :: y :: mo :: d :: _day :: hms :: _ when String.length hms = 6 -> (
      try
        Printf.sprintf "%s-%s-%sT%s:%s:%sZ" y mo d (String.sub hms 0 2) (String.sub hms 2 2)
          (String.sub hms 4 2)
      with _ -> run_id)
  | _ -> run_id

let host_of_run_id run_id =
  match String.split_on_char '-' run_id with h :: _ -> h | [] -> run_id

let build_manifest run_id configs dimensions benches builds comparisons : Contract.manifest =
  {
    schema_version = Contract.schema_version;
    run_id;
    created_at = iso_of_run_id run_id;
    (* only the host is known from a legacy run dir *)
    machine = Result.get_ok (Contract.machine_of_yojson (`Assoc [ ("hostname", `String (host_of_run_id run_id)) ]));
    tool_versions = [];
    configs;
    dimensions;
    comparisons;
    benchmarks = benches;
    builds;
    produced_by = Some adapter_version;
  }

(* ------------------------------------------------------------------ *)
(* Validate-before-write (output is valid by construction, but this     *)
(* catches adapter bugs) and write the contract artifacts.              *)
(* ------------------------------------------------------------------ *)

let rec mkdir_p dir =
  if dir <> "" && dir <> "." && dir <> "/" && not (Sys.file_exists dir) then begin
    mkdir_p (Filename.dirname dir);
    (try Unix.mkdir dir 0o755 with Unix.Unix_error (Unix.EEXIST, _, _) -> ())
  end

let write_json path json =
  let oc = open_out path in
  output_string oc (Yojson.Safe.pretty_to_string json);
  output_char oc '\n';
  close_out oc

(* Split a combined measurement into a per-tool partial: only that tool's metrics
   and raw_ref. olly and perf thus land in separate NDJSON files, and the ingestor
   merges them back by identity — matching how a native runner (where the tools
   finish independently) would emit. *)
let partial_for_tool (m : Contract.measurement) (tool : string) : Contract.measurement option =
  let metrics = List.filter (fun (x : Contract.metric) -> x.source = tool) m.metrics in
  let raw_ref = List.filter (fun (k, _) -> k = tool) m.raw_ref in
  if metrics = [] && raw_ref = [] then None else Some { m with metrics; raw_ref }

(* The run's experiment, without its dimensions (those go in the manifest). *)
let experiment_of rc : (Contract.experiment, string) result =
  match experiment_block rc with
  | None -> Ok { schema_version = None; title = None; question = None; metrics = []; compare = [] }
  | Some block -> (
      match List.find_opt (fun (k, _) -> not (List.mem k [ "title"; "question"; "metrics"; "dimensions"; "compare" ])) block with
      | Some (k, _) -> Error (Printf.sprintf "experiment: unknown field %s" k)
      | None ->
          Result.map_error (fun e -> "experiment: " ^ e)
            (Contract.experiment_of_yojson (`Assoc (List.remove_assoc "dimensions" block))))

let run_adapt rc legacy_dir out_dir =
      let decls = match declared_dimensions rc with Ok d -> d | Error e -> fail [ e ] in
      let experiment = match experiment_of rc with Ok e -> e | Error e -> fail [ e ] in
      List.iter (Printf.eprintf "WARN: dimension %s is declared but nothing references it\n%!") (unreferenced rc decls);
      let run_id, ms, cfgs, benches, builds = load rc decls legacy_dir in
      let cfgs = List.sort (fun (a : Contract.config_descriptor) b -> compare (a.runtime_name, a.all_modifiers) (b.runtime_name, b.all_modifiers)) cfgs in
      let benches = List.sort compare benches in
      let man = build_manifest run_id cfgs decls benches builds (map_comparisons rc) in
      (* self-validate *)
      let bad = ref 0 in
      List.iter
        (fun m ->
          match Contract.measurement_of_yojson (Contract.measurement_to_yojson m) with
          | Ok _ -> () | Error e -> incr bad; Printf.eprintf "INVALID measurement: %s\n%!" e)
        ms;
      (match Contract.manifest_of_yojson (Contract.manifest_to_yojson man) with
       | Ok _ -> () | Error e -> incr bad; Printf.eprintf "INVALID manifest: %s\n%!" e);
      if !bad > 0 then (Printf.eprintf "FATAL: %d invalid artifact(s); not writing\n%!" !bad; exit 1);
      (* the ingestor's dimension and view rules *)
      let spelled e =
        List.fold_left
          (fun e (c : Contract.config_descriptor) ->
            let s = String.concat "|" (Option.value c.runtime_name ~default:c.runtime.version :: c.all_modifiers) in
            Str.global_replace (Str.regexp_string c.config_id) (c.config_id ^ " (" ^ s ^ ")") e)
          e cfgs
      in
      let resolved = match Resolve.resolve man with Ok r -> r | Error e -> fail [ spelled e ] in
      (match Resolve.views resolved experiment with
       | Ok (_, warnings) -> List.iter (Printf.eprintf "WARN: %s\n%!") warnings
       | Error e -> fail [ e ]);
      mkdir_p out_dir;
      write_json (Filename.concat out_dir "manifest.json") (Contract.manifest_to_yojson man);
      (* per-tool NDJSON under measurements/ ; one buffer per tool, written once *)
      let mdir = Filename.concat out_dir "measurements" in
      mkdir_p mdir;
      let tools = [ "olly"; "perf" ] in
      let bufs = Hashtbl.create 4 in
      let buf tool =
        match Hashtbl.find_opt bufs tool with
        | Some b -> b
        | None -> let b = Buffer.create 65536 in Hashtbl.add bufs tool b; b
      in
      List.iter
        (fun m ->
          List.iter
            (fun tool ->
              match partial_for_tool m tool with
              | None -> ()
              | Some p ->
                  Buffer.add_string (buf tool) (Yojson.Safe.to_string (Contract.measurement_to_yojson p));
                  Buffer.add_char (buf tool) '\n')
            tools)
        ms;
      List.iter
        (fun tool ->
          match Hashtbl.find_opt bufs tool with
          | None -> ()
          | Some b ->
              let oc = open_out (Filename.concat mdir (tool ^ ".ndjson")) in
              Buffer.output_buffer oc b;
              close_out oc)
        tools;
      (* experiment.yml is the run's interpretation and may be edited by hand, so
         an existing one is kept. *)
      if experiment <> { schema_version = None; title = None; question = None; metrics = []; compare = [] } then begin
        let path = Filename.concat (Filename.dirname out_dir) "experiment.yml" in
        if Sys.file_exists path then Printf.eprintf "adapter: keeping existing %s\n%!" path
        else
          let y = json_to_yaml (Contract.experiment_to_yojson { experiment with schema_version = Some Contract.schema_version }) in
          match Yaml.to_string y with
          | Ok s -> Out_channel.with_open_bin path (fun oc -> output_string oc s)
          | Error (`Msg e) -> Printf.eprintf "WARN: could not write %s: %s\n%!" path e
      end;
      Printf.eprintf "adapter: wrote %d measurements as per-tool NDJSON + manifest for run %s to %s\n%!"
        (List.length ms) run_id out_dir

let usage () =
  prerr_endline "usage: adapter <legacy-run-dir> <out-dir> [--config <json>]";
  prerr_endline "       adapter --schema-version";
  exit 2

let () =
  let argv = Sys.argv in
  match argv with
  | [| _; "--schema-version" |] ->
      (* the contract version this adapter was built against; running-ng compares
         it to the installed bench-contract package to detect an outdated adapter *)
      print_endline Contract.schema_version
  | _ ->
      let legacy = ref None and out = ref None and config = ref None in
      let i = ref 1 in
      while !i < Array.length argv do
        (match argv.(!i) with
         | "--config" when !i + 1 < Array.length argv ->
             config := Some argv.(!i + 1);
             incr i
         | s when !legacy = None -> legacy := Some s
         | s when !out = None -> out := Some s
         | s -> Printf.eprintf "adapter: unexpected argument %s\n%!" s);
        incr i
      done;
      (match (!legacy, !out) with
       | Some legacy_dir, Some out_dir -> run_adapt (read_run_config ?config:!config legacy_dir) legacy_dir out_dir
       | _ -> usage ())
