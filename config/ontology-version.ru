# Named graphs the reasoner runs over, along with the default graph.
#
# The reasoner only runs over the default graph: copy a named graph into it
# with ADD. Runs at build time, after import.ru and before the reasoner, so the
# copied triples, and what the reasoner infers from them, are queryable in
# the default graph and full-text indexed. The named graph itself stays
# queryable as stored, without inference, with GRAPH <name> { … }.

# e.g. an ontology loaded into its own named graph:
# ADD <https://ns.volunteeringdata.io/0.1.0> TO DEFAULT

# or every named graph:
# INSERT { ?s ?p ?o } WHERE { GRAPH ?g { ?s ?p ?o } }

# To keep the copy in the default graph only, drop the named graph after
# adding it. Don't use MOVE … TO DEFAULT: it empties the default graph first.
# ADD <http://example.org/ontology> TO DEFAULT ;
# DROP GRAPH <http://example.org/ontology>
