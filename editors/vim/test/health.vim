" Test of the health part of `:ZigAnalyzer status` and `:ZigAnalyzer copyReport` against canned
" answers (no server and no LSP client needed):
"   ZA_RESULT=/tmp/result.txt vim -N -u NONE -i NONE --not-a-term -S test/health.vim
" The results go to the file in ZA_RESULT; the exit code is 0 when every check passes.
set nocompatible
let s:root = expand('<sfile>:p:h:h')
execute 'set runtimepath^=' . fnameescape(s:root)
filetype plugin on
syntax on

let s:results = []
let s:failures = 0
function! s:check(cond, what) abort
  call add(s:results, (a:cond ? 'ok   ' : 'FAIL ') . a:what)
  if !a:cond | let s:failures += 1 | endif
  if exists('$ZA_RESULT') && !empty($ZA_RESULT)
    call writefile(s:results, $ZA_RESULT)
  endif
endfunction

let s:health = {
      \ 'level': 'error',
      \ 'summary': 'zig 0.15.1 is not supported (and 1 more)',
      \ 'server': {'version': '0.4.0', 'built_with_zig': '0.17.0', 'log_file': v:null},
      \ 'zig': {'path': '/opt/zig/zig', 'version': '0.15.1', 'lib_dir': '/opt/zig/lib', 'matches_build': v:false,
      \         'supported': v:false, 'error': v:null},
      \ 'projects': [
      \   {'root': '/work/app', 'sub_project': v:false, 'state': 'failed', 'reason': 'build.zig: unable to configure',
      \    'source_files': v:null, 'last_build': v:null},
      \   {'root': '/work/lib', 'sub_project': v:true, 'state': 'loaded', 'reason': v:null, 'source_files': 12,
      \    'last_build': {'at_ms': 1700000000000, 'files': 2, 'diagnostics': 5}},
      \ ],
      \ 'problems': [
      \   {'severity': 'error', 'source': 'zig', 'project': v:null, 'message': 'zig 0.15.1 is not supported'},
      \   {'severity': 'warning', 'source': 'settings', 'project': '/work/app', 'message': 'unknown step lint'},
      \ ],
      \ 'warnings': [
      \   {'at_ms': 1700000000000, 'source': 'settings', 'message': 'older warning'},
      \   {'at_ms': 1700000060000, 'source': 'zig', 'message': 'newer warning'},
      \ ],
      \ 'report': "zig-analyzer 0.4.0\nHealth: error: zig 0.15.1 is not supported\n",
      \ }
let s:perf = {
      \ 'version': '0.4.0', 'revision': 3, 'files': 4, 'writes': 5, 'deep_verifications': 6, 'max_rss_kb': 0, 'heap_bytes': 0,
      \ 'intern_pool_items': 7, 'intern_pool_bytes': 2048, 'queries': [],
      \ }

" A request function with canned answers by method: a Dict of `[result, error]`
function! s:requester(answers) abort
  let l:fn = {'answers': a:answers, 'seen': []}
  function! l:fn.call(method, params, Callback) dict abort
    call add(self.seen, a:method)
    let [l:result, l:error] = get(self.answers, a:method, [v:null, {'message': 'Method not found'}])
    call a:Callback(l:result, l:error)
  endfunction
  return l:fn
endfunction

function! s:status(answers) abort
  let l:r = s:requester(a:answers)
  let l:out = {}
  call zig_analyzer#health#status(l:r.call, {c, e -> extend(l:out, {'combined': c, 'error': e})})
  return [l:out, l:r.seen]
endfunction

function! s:text(combined) abort
  call zig_analyzer#view#show('status', 'status', a:combined, -1)
  let l:lines = getline(1, '$')
  bwipeout!
  return l:lines
endfunction

" Both requests answer: the health summary comes first, the statistics after
let [s:out, s:seen] = s:status({'zig-analyzer/health': [s:health, {}], 'zig-analyzer/status': [s:perf, {}]})
call s:check(s:seen ==# ['zig-analyzer/health', 'zig-analyzer/status'] && empty(s:out.error), 'status asks for the health, then the statistics')
let s:lines = s:text(s:out.combined)
call s:check(s:lines[0] ==# 'zig 0.15.1 is not supported (and 1 more)', 'the first line is the summary')
function! s:line(lines, pattern) abort
  return match(a:lines, a:pattern)
endfunction
call s:check(s:line(s:lines, '^Zig \+0\.15\.1 (differs from the version built with) (not supported)') > 0, 'the zig version with its flags')
call s:check(s:line(s:lines, '^Zig executable \+/opt/zig/zig') > 0, 'the zig executable')
call s:check(s:line(s:lines, 'app  failed$') > 0 && s:line(s:lines, '^    build.zig: unable to configure') > 0, 'a failed project with its reason')
call s:check(s:line(s:lines, 'lib  loaded  (sub-project)') > 0 && s:line(s:lines, '12 source files, last build .*: 2 files, 5 diagnostics') > 0,
      \ 'a loaded sub-project with its last build')
call s:check(s:line(s:lines, '^  error \[zig\] zig 0.15.1 is not supported') > 0 && s:line(s:lines, '^  warning \[settings\] unknown step lint') > 0,
      \ 'the current problems')
let s:newer = s:line(s:lines, 'newer warning')
let s:older = s:line(s:lines, 'older warning')
call s:check(s:newer > 0 && s:older > s:newer, 'the recent warnings, newest first')
let s:perf_at = s:line(s:lines, '^Performance')
call s:check(s:perf_at > s:older && s:line(s:lines, '^Revision \+3') > s:perf_at && s:line(s:lines, '^Queries') > s:perf_at,
      \ 'the performance statistics come after the health')

" A server without the health request: the statistics alone
let [s:out, s:seen] = s:status({'zig-analyzer/status': [s:perf, {}]})
call s:check(empty(s:out.error) && s:out.combined.health is v:null && s:out.combined.health_error ==# 'Method not found', 'a server without health falls back')
let s:lines = s:text(s:out.combined)
call s:check(s:lines[0] =~# '^Health \+not available: Method not found' && s:line(s:lines, '^Revision \+3') > 0, 'the fallback view keeps the statistics')

" Health without statistics
let [s:out, s:seen] = s:status({'zig-analyzer/health': [s:health, {}]})
let s:lines = s:text(s:out.combined)
call s:check(empty(s:out.error) && s:lines[0] ==# s:health.summary && s:line(s:lines, '^Performance') < 0, 'health alone is shown')

" Neither request answers
let [s:out, s:seen] = s:status({})
call s:check(s:out.error.message ==# 'Method not found', 'no answer at all is an error')

" A healthy project without problems or warnings
let s:ok = deepcopy(s:health)
let s:ok.level = 'ok'
let s:ok.summary = 'zig 0.17.0, 1 project loaded'
let s:ok.problems = []
let s:ok.warnings = []
let s:ok.projects = [s:ok.projects[1]]
let s:lines = s:text({'health': s:ok, 'health_error': '', 'status': v:null})
call s:check(s:line(s:lines, '^Problems') >= 0 && s:lines[s:line(s:lines, '^Problems') + 1] =~# 'none'
      \ && s:lines[s:line(s:lines, '^Recent warnings') + 1] =~# 'none', 'empty problems and warnings say none')

" The report
function! s:report(answers) abort
  let l:r = s:requester(a:answers)
  let l:out = {}
  call zig_analyzer#health#report(l:r.call, {t, e -> extend(l:out, {'text': t, 'error': e})})
  return l:out
endfunction
let s:out = s:report({'zig-analyzer/health': [s:health, {}]})
call s:check(s:out.text ==# s:health.report && empty(s:out.error), 'the report is the server report')
let s:out = s:report({})
call s:check(s:out.text ==# '' && s:out.error.message =~# 'no health report.*Method not found', 'a server without health has no report')
let s:out = s:report({'zig-analyzer/health': [extend(copy(s:health), {'report': v:null}), {}]})
call s:check(!empty(s:out.error), 'an answer without a report is an error')

" The statistics go to the server the health was asked of, even when the current buffer (and with
" it the server resolved for it) changed in between: the requester is bound once, up front
let s:log = []
function! s:bound(server) abort
  let l:fn = {'server': a:server}
  function! l:fn.call(method, params, Callback) dict abort
    call add(s:log, self.server . ' ' . a:method)
    call a:Callback(a:method ==# 'zig-analyzer/health' ? s:health : s:perf, {})
  endfunction
  return l:fn.call
endfunction
let s:current = 'A'
let s:Bound = s:bound(s:current)
let s:current = 'B'
call zig_analyzer#health#status(s:Bound, {c, e -> 0})
call s:check(s:log ==# ['A zig-analyzer/health', 'A zig-analyzer/status'], 'both status requests reach the server bound at the start')

let s:set = zig_analyzer#health#copy("line one\nline two\n")
call s:check(index(s:set, '"') >= 0 && getreg('"') ==# "line one\nline two\n", 'the report is copied to the unnamed register')

call add(s:results, s:failures == 0 ? 'all checks passed' : s:failures . ' checks failed')
if s:failures > 0
  call extend(s:results, split(execute('messages'), "\n"))
endif
if exists('$ZA_RESULT') && !empty($ZA_RESULT)
  call writefile(s:results, $ZA_RESULT)
endif
execute s:failures == 0 ? 'qa!' : 'cquit!'
