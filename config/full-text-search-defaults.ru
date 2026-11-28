# Full-text search: properties included in the default search.
#
# Run against the loaded data at build time, before the text index is built.
# All sub-properties of <urn:triple-store:text-index:default> are indexed in the "fts_index_default" field.
# Inferred triples are removed once the index is built, so they never show up in query results. Leave the INSERT empty for no default search.

PREFIX rdfs: <http://www.w3.org/2000/01/rdf-schema#>

INSERT DATA {
    rdfs:label   rdfs:subPropertyOf <urn:triple-store:text-index:default> .
    rdfs:comment rdfs:subPropertyOf <urn:triple-store:text-index:default> .
}
