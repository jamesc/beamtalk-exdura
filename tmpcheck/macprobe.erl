-module(macprobe).
-export([main/0]).
addr(P) -> #{family => local, path => list_to_binary(P)}.
conn(P) -> {ok,S}=socket:open(local,stream), R=socket:connect(S,addr(P),1000), socket:close(S), R.
p(L,V) -> io:format("~-45s ~p~n",[L,V]).
main() ->
  D = "d", file:make_dir(D),
  p("os", {os:type(), os:version()}), p("TMPDIR", {os:getenv("TMPDIR"), length(os:getenv("TMPDIR",""))}),
  {ok,L}=socket:open(local,stream), ok=socket:bind(L,addr("d/a.new")),
  p("connect, bound, not listening", conn("d/a.new")),
  ok=socket:listen(L,128),
  p("link", file:make_link("d/a.new","d/1")), p("link again", file:make_link("d/a.new","d/1")),
  p("connect original", conn("d/a.new")), p("connect link", conn("d/1")),
  p("delete original", file:delete("d/a.new")), p("connect link after delete", conn("d/1")),
  file:make_symlink("d","sym"), p("connect through symlink", conn("sym/1")),
  file:write_file("d/plain",""), p("connect plain file", conn("d/plain")),
  p("connect missing", conn("d/none")),
  %% nobody accepts: fill the backlog
  Rs=[conn("d/1") || _ <- lists:seq(1,200)],
  p("200 connects, none accepted", lists:foldl(fun(R,M)->maps:update_with(R,fun(N)->N+1 end,1,M) end,#{},Rs)),
  p("position of first failure", length(lists:takewhile(fun(R)->R=:=ok end,Rs))),
  socket:close(L), p("connect after close", conn("d/1")),
  [begin {ok,B}=socket:open(local,stream), F=lists:duplicate(N-2,$x), p("bind path of bytes "++integer_to_list(N), catch socket:bind(B,addr("d/"++F))), socket:close(B) end || N <- [100,103,104,105,107,108]],
  os:cmd("cp -R d copy"), p("cp -R copy", [{F,element(3,element(2,file:read_file_info("copy/"++F)))}||F<-element(2,file:list_dir("copy"))]),
  p("connect copy", conn("copy/1")),
  p("tar", os:cmd("tar cf t.tar d; echo status $?")),
  halt().
