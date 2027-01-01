# Examples of Structurizr DSL

- `upstream/` is from [structurizr/java](https://github.com/structurizr/java), `structurizr-dsl/src/test/resources/dsl`,
  release v5.0.3, commit `155da59dca85b2cd6d791c2e6355abaa0349f7f3`. Apache License 2.0, see `LICENSE`. The files are not
  changed. `logo.png` is there for `test.dsl`. Those that need other files, scripts or parts of the language that znotes
  does not have are not here.
- `own/` is written for znotes: what the examples above do not touch.
- `extend/` is the folder of the same name next to those of `upstream/`, without what extends JSON or an address.
- `include/` is written for znotes too: `workspace.dsl` includes the files and folders next to it.
- `expected.txt` is what Structurizr itself makes of all of them: the views that its page shows, and what is
  in them. Filtering and nodes with nothing in them are the work of that page, so `Dump.java` does it. In `a -> b {` this
  version takes `{` for the description of a step; `Dump.java` leaves it out. The file is written by
  `scripts/structurizr-reference.sh`, which needs Java 17 and the network. The tests and the build need neither.
- `slow-first-view.dsl` has two views: the first one takes longer to draw than znotes waits, the second one is small.
- `shifted-layout.dsl`: a line of it is lost, and the layout with straight lines stands aside of the first one.
