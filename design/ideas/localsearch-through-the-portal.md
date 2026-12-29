# localsearch from a Flatpak: name the graphs in every query

For Puri as a Flatpak
([its idea](https://github.com/mvysny/puri/blob/master/design/ideas/flatpak.md)). A sandbox reaches
GNOME's file index only through TinySPARQL's portal, and there {Pikuri::Fileindex::LocalSearch}'s
search and read fail. One change to the queries fixes it, and the same queries then run in and out
of a sandbox.

Measured 2026-12-29 on Fedora 45: TinySPARQL and LocalSearch 3.12.0, GNOME runtime 51, whose
`tinysparql` command is what ran in the sandbox.

## What happens today

The portal grants an app some graphs and refuses the unnamed default one. The app's manifest asks for:

```
--add-policy=Tracker3.dbus:org.freedesktop.LocalSearch3=tracker:Documents
--add-policy=Tracker3.dbus:org.freedesktop.LocalSearch3=tracker:FileSystem
```

With both granted:

| Query | Through the portal |
|---|---|
| `SEARCH_QUERY`, `PATHS_QUERY`, `READ_QUERY` | `Access to graph is disallowed 'DEFAULT'` |
| `PROBE_QUERY` | answers |

- **So `unavailable_reason` says the index is ready, and then every search fails.**
- **`read_text` hides it:** it rescues `CommandError` into `nil`, which reads as "not indexed".
- Not every query without a `GRAPH` is refused: a plain join, the probe's kind, gets through. Don't
  take one that answers as proof for the others.
- With no policy at all the connection itself fails, "not found in Tracker policy", and
  `unavailable_reason` then asks whether `localsearch` is installed, the wrong advice there.

## The change

Every pattern goes in the graph that holds it. File names, URLs and `nie:dataSource` are in
`tracker:FileSystem`; the text, its rank and its snippet in `tracker:Documents`:

```sparql
WHERE {
  {
    GRAPH tracker:FileSystem { ?f fts:match ~group0 . BIND (fts:rank(?f) AS ?rank) }
    BIND ("" AS ?snippet)
    BIND (0 AS ?group)
  } UNION {
    GRAPH tracker:Documents {
      ?elem fts:match ~group0 ; nie:isStoredAs ?f .
      BIND (fts:rank(?elem) AS ?rank)
      BIND (fts:snippet(?elem, ">>", "<<", "…", 40) AS ?snippet)
    }
    BIND (0 AS ?group)
  }
  GRAPH tracker:FileSystem { ?f nie:url ?url ; nie:dataSource ?source }
  OPTIONAL {
    GRAPH tracker:Documents { ?stored nie:isStoredAs ?f ; nie:plainTextContent ?text }
    BIND (STRLEN(?text) AS ?length)
    BIND (IF(?length <= 600, ?text, "") AS ?short)
  }
  FILTER (tracker:available(?source))
  FILTER (STRSTARTS(?url, ~folder0))
}
```

`nie:dataSource(?f)` in the filter becomes the bound `?source`. The `SELECT`, `GROUP BY`, `ORDER BY`
and `LIMIT` stay. The other queries change the same way.

Tried as a patch in a script, nothing is in the code:

- On a real index, three words, 21, 0 and 7 hits: the same rows in the same order as today's query,
  every cell equal, on the host and through the portal.
- On the specs' private index, with and without the `CONSTRAINT` below: a search of two groups, `paths`,
  `read_text` and the probe all answer, a file indexed by name only included. Of these only the search
  also ran through the real portal.

## A spec without a Flatpak

A `CONSTRAINT` before the `SELECT` makes the host refuse what the portal refuses, with the same error:

```sparql
CONSTRAINT GRAPH <http://tracker.api.gnome.org/ontology/v3/tracker#Documents>,
                 <http://tracker.api.gnome.org/ontology/v3/tracker#FileSystem>
```

Written so, it works; two `CONSTRAINT GRAPH` clauses with the short names refused both graphs. On all
six queries tried, it and the portal agreed. So `local_search_index_spec.rb` can run each query with it
against `PrivateLocalSearch`.

## Open questions

- `Q_media_metadata`: today's text branch reads every graph, so it should also match a song's or a
  photo's title, which are in `tracker:Audio` and `tracker:Pictures` (reasoning, not measured). The new
  one doesn't, though such a file is still found by its name. A graph that isn't granted looks empty
  and raises nothing, so naming them too would cost the sandbox nothing. Worth it for a document
  search?
- `Q_probe`: which files should count as "something is indexed here"?
  - The probe in both graphs, as above, wants a file with an element in `tracker:Documents`, so a
    folder of photos alone would become "nothing is indexed" (reasoning). For a folder of source code
    alone, today's probe says that already (tried).
  - One in `tracker:FileSystem` alone calls the code folder ready, whose names a search does find, and
    a folder holding only folders not (both tried). But it can't notice that `tracker:Documents`
    wasn't granted.
- `Q_refused_read`: should `read_text` still turn a refused query into "not indexed"?

## When it graduates

Which graph holds what, and the `CONSTRAINT` trick, go to `pikuri-fileindex/design/architecture.md`
and `testing.md`; why each pattern names its graph to {Pikuri::Fileindex::LocalSearch}'s yardoc, as
nothing outside a sandbox shows it. Then Puri bumps pikuri and adds the policy.
