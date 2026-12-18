" Queries go through the Databricks SQL Statement Execution API by way of
" `databricks api post`.  jq builds the request body from the query and renders
" the JSON response as a table.

function! db#adapter#databricks#canonicalize(url) abort
  return substitute(a:url, '^databricks:/\@!', 'databricks:///', '')
endfunction

function! db#adapter#databricks#auth_input() abort
  return v:false
endfunction

function! s:env(url) abort
  let profile = get(db#url#parse(a:url), 'host', '')
  return empty(profile) ? [] : ['env', 'DATABRICKS_CONFIG_PROFILE=' . profile]
endfunction

function! s:path(url) abort
  return split(get(db#url#parse(a:url), 'path', ''), '/')
endfunction

let s:request = join([
      \ '{statement: ., warehouse_id: $warehouse, format: "JSON_ARRAY",',
      \ ' disposition: "INLINE", wait_timeout: "50s", on_wait_timeout: "CANCEL"}',
      \ '+ (if $catalog == "" then {} else {catalog: $catalog} end)',
      \ '+ (if $schema == "" then {} else {schema: $schema} end)',
      \ '+ (if ($row_limit | tonumber? // 0) > 0 then {row_limit: ($row_limit | tonumber)} else {} end)',
      \ ], "\n")

let s:format = join([
      \ 'def cell: if . == null then "NULL"',
      \ '  else tostring | gsub("\r?\n"; "\\n") | gsub("\t"; "\\t") end;',
      \ 'def pad($n): . + (" " * ($n - length));',
      \ 'def plural($n): "\($n) row" + (if $n == 1 then "" else "s" end);',
      \ 'input | .result.data_array = (.result.data_array // []) + [inputs | .data_array // [] | .[]]',
      \ '| if .status.state != "SUCCEEDED" then',
      \ '  "ERROR: " + (.status.error.message // "statement \(.status.state)" | sub("^\\s+"; "")) + "\n"',
      \ '  | halt_error(1)',
      \ 'elif (.manifest.schema.columns // []) == [] then "OK"',
      \ 'else',
      \ '  .manifest as $m',
      \ '  | ([$m.schema.columns | map(.name)] + (.result.data_array // [] | map(map(cell)))) as $t',
      \ '  | [range($t[0] | length) as $i | [$t[][$i] | length] | max] as $w',
      \ '  | ("+" + ($w | map("-" * (. + 2)) | join("+")) + "+") as $sep',
      \ '  | def line: . as $r | "| " + ([range($w | length) as $i | $r[$i] | pad($w[$i])] | join(" | ")) + " |";',
      \ '  ($t | length - 1) as $n',
      \ '  | $sep, ($t[0] | line), $sep, ($t[1:][] | line), $sep,',
      \ '    "(" + plural($n)',
      \ '    + (if $m.truncated then ", truncated by row_limit=\($row_limit)"',
      \ '       elif $n < $m.total_row_count then ", showing first \($n) of \($m.total_row_count)"',
      \ '       else "" end) + ")"',
      \ 'end',
      \ ], "\n")

let s:script = join([
      \ 'request=$1 format=$2 warehouse=$3 catalog=$4 schema=$5 row_limit=$6',
      \ 'shift 6',
      \ 'if [ -z "$warehouse" ]; then',
      \ '  echo "DB: databricks URL requires ?warehouse_id=<id>" >&2',
      \ '  exit 1',
      \ 'fi',
      \ 'response=$(jq -Rs --arg warehouse "$warehouse" --arg catalog "$catalog" --arg schema "$schema" --arg row_limit "$row_limit" "$request" "$@" |',
      \ '  databricks api post /api/2.0/sql/statements --json @/dev/stdin) || exit',
      \ '{',
      \ '  printf "%s\n" "$response"',
      \ '  link=$(printf "%s\n" "$response" | jq -r ".result.next_chunk_internal_link // empty")',
      \ '  while [ -n "$link" ]; do',
      \ '    chunk=$(databricks api get "$link") || exit',
      \ '    printf "%s\n" "$chunk"',
      \ '    link=$(printf "%s\n" "$chunk" | jq -r ".next_chunk_internal_link // empty")',
      \ '  done',
      \ '} | jq -nr --arg row_limit "$row_limit" "$format"',
      \ ], "\n")

function! db#adapter#databricks#filter(url) abort
  let params = db#url#parse(a:url).params
  let [catalog, schema; _] = s:path(a:url) + ['', '']
  return s:env(a:url) + ['sh', '-c', s:script, 'databricks', s:request, s:format,
        \ get(params, 'warehouse_id', ''), catalog, schema,
        \ get(params, 'row_limit', 1000)]
endfunction

function! db#adapter#databricks#input(url, in) abort
  return db#adapter#databricks#filter(a:url) + [a:in]
endfunction

function! s:names(url, args) abort
  try
    let out = json_decode(join(db#systemlist(s:env(a:url) + ['databricks'] + a:args + ['-o', 'json']), "\n"))
  catch
    return []
  endtry
  if type(out) == type({})
    let out = get(out, 'profiles', [])
  endif
  return type(out) == type([]) ? map(out, 'v:val.name') : []
endfunction

function! db#adapter#databricks#complete_opaque(url) abort
  return map(s:names('databricks:///', ['auth', 'profiles', '--skip-validate']), '"//" . v:val . "/"')
endfunction

function! db#adapter#databricks#complete_database(url) abort
  let pre = matchstr(a:url, '^[^:]\+://[^/]*/')
  let catalog = matchstr(a:url, '^[^:]\+://[^/]*/\zs[^/?]*\ze/')
  if empty(catalog)
    return map(s:names(pre, ['catalogs', 'list']), 'v:val . "/"')
  endif
  return map(s:names(pre, ['schemas', 'list', catalog]), 'catalog . "/" . v:val')
endfunction

function! db#adapter#databricks#tables(url) abort
  let path = s:path(a:url)
  if len(path) < 2
    return []
  endif
  return s:names(a:url, ['tables', 'list', path[0], path[1],
        \ '--omit-columns', '--omit-properties', '--omit-username'])
endfunction
