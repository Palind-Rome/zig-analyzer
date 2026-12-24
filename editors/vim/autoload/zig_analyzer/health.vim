" The `zig-analyzer/health` request: what `:ZigAnalyzer status` shows first, and the report that
" `:ZigAnalyzer copyReport` copies. `Request` is `zig_analyzer#request` (or a stand-in): a Funcref
" taking the method, the params, and `Callback(result, error)`.

" Requests the health and then the performance statistics, and calls `Done(combined, error)`.
" `combined` has `health` (v:null when the server answered no health), `health_error` (why, or ''),
" and `status` (v:null when the request failed). `error` is set only when neither is available.
function! zig_analyzer#health#status(Request, Done) abort
  let l:combined = {'health': v:null, 'health_error': '', 'status': v:null}
  call a:Request('zig-analyzer/health', v:null, function('s:health_reply', [a:Request, a:Done, l:combined]))
endfunction

function! s:health_reply(Request, Done, combined, result, error) abort
  if empty(a:error) && type(a:result) == v:t_dict
    let a:combined.health = a:result
  else
    let a:combined.health_error = empty(a:error) ? 'empty answer' : get(a:error, 'message', string(a:error))
  endif
  call a:Request('zig-analyzer/status', v:null, function('s:status_reply', [a:Done, a:combined]))
endfunction

function! s:status_reply(Done, combined, result, error) abort
  if empty(a:error) && type(a:result) == v:t_dict
    let a:combined.status = a:result
  endif
  if a:combined.health is v:null && a:combined.status is v:null
    call a:Done(a:combined, empty(a:error) ? {'message': a:combined.health_error} : a:error)
  else
    call a:Done(a:combined, {})
  endif
endfunction

" Requests the health and calls `Done(report, error)` with its plain-text `report`
function! zig_analyzer#health#report(Request, Done) abort
  call a:Request('zig-analyzer/health', v:null, function('s:report_reply', [a:Done]))
endfunction

function! s:report_reply(Done, result, error) abort
  if !empty(a:error)
    call a:Done('', {'message': 'the server has no health report: ' . get(a:error, 'message', string(a:error))})
  elseif type(a:result) != v:t_dict || type(get(a:result, 'report', v:null)) != v:t_string
    call a:Done('', {'message': 'the server answered no health report'})
  else
    call a:Done(a:result.report, {})
  endif
endfunction

" Puts `text` in the unnamed register and, when Vim has a clipboard, in the clipboard registers;
" returns the names of the registers set
function! zig_analyzer#health#copy(text) abort
  let l:names = ['"']
  if has('clipboard')
    let l:names += has('unix') && !has('mac') ? ['+', '*'] : ['*']
  endif
  let l:set = []
  for l:name in l:names
    try
      call setreg(l:name, a:text)
      call add(l:set, l:name)
    catch
    endtry
  endfor
  return l:set
endfunction
