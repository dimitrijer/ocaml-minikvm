.PHONY: all check demo trace dump-sregs clean

all:
	dune build

check:
	dune exec src/main.exe -- check

demo:
	dune exec src/main.exe -- run

trace:
	dune exec src/main.exe -- run --trace

dump-sregs:
	dune exec src/main.exe -- dump-sregs

clean:
	dune clean