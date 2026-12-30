# Local Music Unified Catalog

Server synchronization and true local files have separate sources of truth. The app combines them when presenting the catalog.

- `auralis-local` is an entity namespace, not a `ServerAccount` and never owns OpenSubsonic credentials.
- Apple Library, Search and Assistant include each enabled server and true local files. An empty enabled set exposes local files only.
- The Apple default server supplies the destination for a new empty playlist. Existing entities use their own `GlobalID`, and a playlist can contain tracks from its own server.
- Apple publishes security-scoped scan results to the in-memory `LibraryCatalog` and transactionally mirrors local artist/album/track rows into the existing SQLite catalog for Agent/FTS resolution.
- Android composes Room-backed remote data with the SAF local runtime through `UnifiedCatalogRepository`; remote mutations still use the original server-scoped repository.
- Semantic collision grounding always uses the unified playable catalog and never returns an LLM-only song that is absent from the real catalog.
- Apple Assistant entity validation accepts identifiers from enabled servers and true local files. Disabling a saved server removes its identifiers from that scope.

This layer intentionally does not turn local files into a fake server and does not change the playback engines introduced before PR3.
