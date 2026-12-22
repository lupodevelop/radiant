import gleam/dict.{type Dict}
import gleam/http.{type Method, Get, Head}
import gleam/int
import gleam/list
import gleam/result
import gleam/string
import radiant/internal/path as ipath

pub type Node(handler) {
  Node(
    handlers: Dict(Method, handler),
    literals: Dict(String, Node(handler)),
    captures: List(#(String, ipath.ParamType, Node(handler))),
    wildcards: Dict(Method, #(String, handler)),
  )
}

/// A matched handler, the method it was registered for, and the path params.
pub type Match(handler) =
  #(handler, Method, Dict(String, String))

pub fn new() -> Node(handler) {
  Node(
    handlers: dict.new(),
    literals: dict.new(),
    captures: [],
    wildcards: dict.new(),
  )
}

// ---------------------------------------------------------------------------
// Insert
// ---------------------------------------------------------------------------

pub fn insert(
  node: Node(handler),
  method: Method,
  segments: List(ipath.Segment),
  handler: handler,
) -> Node(handler) {
  case segments {
    [] -> Node(..node, handlers: dict.insert(node.handlers, method, handler))
    [first, ..rest] ->
      case first {
        ipath.Literal(s) -> {
          let child = dict.get(node.literals, s) |> unwrap_or_new
          Node(
            ..node,
            literals: dict.insert(
              node.literals,
              s,
              insert(child, method, rest, handler),
            ),
          )
        }
        ipath.Capture(name, ptype) -> {
          let #(child, other) = pop_capture(node.captures, name, ptype)
          let updated = insert(child, method, rest, handler)
          // Keep captures sorted by specificity: IntT before StringT so that
          // a more-constrained segment always takes priority at match time.
          Node(..node, captures: insert_capture(other, name, ptype, updated))
        }
        // Path validation guarantees that a wildcard is the last segment.
        ipath.Wildcard(name) ->
          Node(
            ..node,
            wildcards: dict.insert(node.wildcards, method, #(name, handler)),
          )
      }
  }
}

fn unwrap_or_new(r: Result(Node(handler), Nil)) -> Node(handler) {
  case r {
    Ok(n) -> n
    Error(_) -> new()
  }
}

// Insert a capture entry maintaining specificity order: IntT before StringT.
fn insert_capture(
  captures: List(#(String, ipath.ParamType, Node(handler))),
  name: String,
  ptype: ipath.ParamType,
  child: Node(handler),
) -> List(#(String, ipath.ParamType, Node(handler))) {
  let entry = #(name, ptype, child)
  case ptype {
    ipath.IntT -> [entry, ..captures]
    ipath.StringT -> list.append(captures, [entry])
  }
}

fn pop_capture(
  captures: List(#(String, ipath.ParamType, Node(handler))),
  name: String,
  ptype: ipath.ParamType,
) -> #(Node(handler), List(#(String, ipath.ParamType, Node(handler)))) {
  case captures {
    [] -> #(new(), [])
    [#(n, p, child), ..rest] if n == name && p == ptype -> #(child, rest)
    [other, ..rest] -> {
      let #(found, remaining) = pop_capture(rest, name, ptype)
      #(found, [other, ..remaining])
    }
  }
}

// ---------------------------------------------------------------------------
// Duplicate-check lookup (uses Segment keys, not String keys)
// ---------------------------------------------------------------------------

pub fn get_handler(
  node: Node(handler),
  segments: List(ipath.Segment),
  method: Method,
) -> Result(handler, Nil) {
  case segments {
    [] -> dict.get(node.handlers, method)
    [first, ..rest] ->
      case first {
        ipath.Literal(s) ->
          case dict.get(node.literals, s) {
            Ok(child) -> get_handler(child, rest, method)
            Error(_) -> Error(Nil)
          }
        ipath.Capture(name, ptype) ->
          case find_capture(node.captures, name, ptype) {
            Ok(child) -> get_handler(child, rest, method)
            Error(_) -> Error(Nil)
          }
        ipath.Wildcard(_) ->
          dict.get(node.wildcards, method)
          |> result.map(fn(entry) { entry.1 })
      }
  }
}

fn find_capture(
  captures: List(#(String, ipath.ParamType, Node(handler))),
  name: String,
  ptype: ipath.ParamType,
) -> Result(Node(handler), Nil) {
  case captures {
    [] -> Error(Nil)
    [#(n, p, child), ..rest] ->
      case n == name && p == ptype {
        True -> Ok(child)
        False -> find_capture(rest, name, ptype)
      }
  }
}

// ---------------------------------------------------------------------------
// Capture ambiguity detection (build time)
// ---------------------------------------------------------------------------

/// Walk the tree along `segments` and return `Ok(existing_name)` if a capture
/// with the same ParamType but a different name already exists at the same depth.
/// Returns `Error(Nil)` when no conflict is found.
pub fn check_capture_ambiguity(
  node: Node(handler),
  segments: List(ipath.Segment),
) -> Result(String, Nil) {
  case segments {
    [] -> Error(Nil)
    [first, ..rest] ->
      case first {
        ipath.Literal(s) ->
          case dict.get(node.literals, s) {
            Ok(child) -> check_capture_ambiguity(child, rest)
            Error(_) -> Error(Nil)
          }
        ipath.Capture(name, ptype) ->
          case
            list.find(node.captures, fn(c) {
              let #(cname, cptype, _) = c
              cptype == ptype && cname != name
            })
          {
            Ok(#(cname, _, _)) -> Ok(cname)
            Error(_) ->
              case find_capture(node.captures, name, ptype) {
                Ok(child) -> check_capture_ambiguity(child, rest)
                Error(_) -> Error(Nil)
              }
          }
        ipath.Wildcard(_) -> Error(Nil)
      }
  }
}

// ---------------------------------------------------------------------------
// Match (request time)
// ---------------------------------------------------------------------------

pub fn match(
  node: Node(handler),
  method: Method,
  segments: List(String),
) -> Result(Match(handler), Nil) {
  do_match(node, method, segments, dict.new())
}

fn do_match(
  node: Node(handler),
  method: Method,
  segments: List(String),
  params: Dict(String, String),
) -> Result(Match(handler), Nil) {
  case segments {
    [] ->
      case find_method(node.handlers, method) {
        Ok(#(handler, matched)) -> Ok(#(handler, matched, params))
        Error(_) -> try_wildcard(node, method, [], params)
      }
    [seg, ..rest] -> {
      // 1. Literal — O(1)
      let lit = case dict.get(node.literals, seg) {
        Ok(child) -> do_match(child, method, rest, params)
        Error(_) -> Error(Nil)
      }
      case lit {
        Ok(r) -> Ok(r)
        Error(_) -> {
          // 2. Captures — O(captures per level), typically 0 or 1
          let cap = try_captures(node.captures, method, seg, rest, params)
          case cap {
            Ok(r) -> Ok(r)
            Error(_) ->
              // 3. Wildcard — O(1)
              try_wildcard(node, method, segments, params)
          }
        }
      }
    }
  }
}

fn try_captures(
  captures: List(#(String, ipath.ParamType, Node(handler))),
  method: Method,
  seg: String,
  rest: List(String),
  params: Dict(String, String),
) -> Result(Match(handler), Nil) {
  case captures {
    [] -> Error(Nil)
    [#(name, ptype, child), ..remaining] -> {
      let valid = case ptype {
        ipath.StringT -> True
        ipath.IntT ->
          case int.parse(seg) {
            Ok(_) -> True
            Error(_) -> False
          }
      }
      case valid {
        True ->
          case do_match(child, method, rest, dict.insert(params, name, seg)) {
            Ok(r) -> Ok(r)
            Error(_) -> try_captures(remaining, method, seg, rest, params)
          }
        False -> try_captures(remaining, method, seg, rest, params)
      }
    }
  }
}

fn try_wildcard(
  node: Node(handler),
  method: Method,
  segments: List(String),
  params: Dict(String, String),
) -> Result(Match(handler), Nil) {
  find_method(node.wildcards, method)
  |> result.map(fn(found) {
    let #(#(name, handler), matched) = found
    #(handler, matched, dict.insert(params, name, string.join(segments, "/")))
  })
}

/// Look up a method on one node. HEAD falls back to GET here, not after the
/// whole tree has been searched, so both resolve to the same route.
fn find_method(
  entries: Dict(Method, entry),
  method: Method,
) -> Result(#(entry, Method), Nil) {
  case dict.get(entries, method), method {
    Ok(entry), _ -> Ok(#(entry, method))
    Error(_), Head ->
      dict.get(entries, Get) |> result.map(fn(entry) { #(entry, Get) })
    Error(_), _ -> Error(Nil)
  }
}

// ---------------------------------------------------------------------------
// Allowed methods (for 405 responses)
// ---------------------------------------------------------------------------

pub fn allowed_methods(
  node: Node(handler),
  segments: List(String),
) -> List(Method) {
  do_allowed(node, segments)
  |> list.flat_map(fn(method) {
    case method {
      Get -> [Get, Head]
      _ -> [method]
    }
  })
  |> list.unique
}

fn do_allowed(node: Node(handler), segments: List(String)) -> List(Method) {
  case segments {
    [] -> list.append(dict.keys(node.handlers), dict.keys(node.wildcards))
    [seg, ..rest] -> {
      let lit = case dict.get(node.literals, seg) {
        Ok(child) -> do_allowed(child, rest)
        Error(_) -> []
      }
      let cap = captures_allowed(node.captures, seg, rest)
      let wc = dict.keys(node.wildcards)
      list.append(lit, list.append(cap, wc))
    }
  }
}

fn captures_allowed(
  captures: List(#(String, ipath.ParamType, Node(handler))),
  seg: String,
  rest: List(String),
) -> List(Method) {
  list.flat_map(captures, fn(c) {
    let #(_, ptype, child) = c
    let valid = case ptype {
      ipath.StringT -> True
      ipath.IntT ->
        case int.parse(seg) {
          Ok(_) -> True
          Error(_) -> False
        }
    }
    case valid {
      True -> do_allowed(child, rest)
      False -> []
    }
  })
}

// ---------------------------------------------------------------------------
// Route introspection
// ---------------------------------------------------------------------------

pub fn to_routes(
  node: Node(handler),
) -> List(#(Method, List(ipath.Segment), handler)) {
  do_to_routes(node, [])
}

fn do_to_routes(
  node: Node(handler),
  acc: List(ipath.Segment),
) -> List(#(Method, List(ipath.Segment), handler)) {
  let current =
    list.map(dict.to_list(node.handlers), fn(h) {
      #(h.0, list.reverse(acc), h.1)
    })

  let lit =
    list.flat_map(dict.to_list(node.literals), fn(e) {
      do_to_routes(e.1, [ipath.Literal(e.0), ..acc])
    })

  let cap =
    list.flat_map(node.captures, fn(c) {
      do_to_routes(c.2, [ipath.Capture(c.0, c.1), ..acc])
    })

  let wc =
    list.map(dict.to_list(node.wildcards), fn(e) {
      let #(method, #(name, handler)) = e
      #(method, list.reverse([ipath.Wildcard(name), ..acc]), handler)
    })

  list.append(current, list.append(lit, list.append(cap, wc)))
}
