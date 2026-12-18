# 0001 — Self-hosted Cognee as the Hermes memory provider

- **Status:** Proposed (awaiting review)
- **Date:** 2026-12-18
- **Scope:** memory configuration for the Hermes profiles on this machine
  (the 7 specialists declared here + the existing profiles under `~/.hermes/profiles/`)

## Context

Today every Hermes profile runs with built-in memory only (`MEMORY.md` / `USER.md`,
`memory_enabled: true`, no `memory.provider`). Each profile therefore learns alone and
forgets anything that does not fit in those two files.

Hermes supports one external memory provider at a time. Cognee ships one in the Hermes
plugin catalog (`hermes plugins install cognee`, catalog plugin 1.4.3, maintained by
Cognee). It turns sessions into a knowledge graph, recalls context before each prompt,
promotes a session's turns into the graph at session end (`improve()`), and adds the
tools `cognee_recall`, `cognee_remember`, `cognee_forget`, `cognee_switch_dataset`,
`cognee_code_search` and `cognee_recap`.

Requirements:

1. **Self-hosted**: no Cognee Cloud, nothing stored outside this machine.
2. **Neo4j** as the graph database, or something better if there is one.
3. One shared memory for several Hermes profiles, without database-lock risk.

## Decision

Run a **self-hosted Cognee server in Docker** (`cognee/docker-compose.yml`) backed by
**Neo4j 5.26 + APOC** for the graph and **Postgres 17 + pgvector** for vectors and
relational data. Point every Hermes profile at it in the plugin's **remote mode**
(`COGNEE_BASE_URL=http://127.0.0.1:8020`) with an API key minted on that server.

```mermaid
flowchart LR
  subgraph hermes["Hermes profiles (one HERMES_HOME each)"]
    p1["default"]
    p2["code-reviewer"]
    p3["… other profiles"]
  end
  subgraph stack["docker compose: hermes-cognee (127.0.0.1 only)"]
    api["cognee 1.6.16<br/>REST API :8020"]
    neo["Neo4j 5.26 + APOC<br/>graph"]
    pg["Postgres 17 + pgvector<br/>vectors + relational"]
  end
  llm["OpenRouter<br/>LLM for cognify + embeddings"]

  p1 & p2 & p3 -->|"X-Api-Key, HTTP"| api
  api --> neo
  api --> pg
  api -->|"graph extraction, embeddings"| llm
```

### Why remote mode on a self-hosted server, not the plugin's local mode

The plugin's local mode spawns a cognee server from a private venv on `127.0.0.1:8011`
with the embedded stores (SQLite + Ladybug/Kuzu + LanceDB) in `~/.cognee`. Those stores
are single-writer, the server is started by whichever profile or plugin reaches the port
first (and keeps *that* profile's LLM key), and it retires itself 60 s after the last
agent leaves. A long-running compose stack with real database servers removes all three
issues: concurrent writers are fine, the configuration is declared once, and the
lifecycle is independent of Hermes sessions. Remote mode is plain HTTP from Hermes, so
nothing is installed into Hermes's own Python environment.

### Graph database: Neo4j (kept)

| Option | Verdict |
|---|---|
| **Neo4j 5.26 Community + APOC** | **Chosen.** Cognee's documentation lists it as the recommended production graph store. 5.26 is the version Cognee's own compose pins for driver compatibility. APOC is needed for typed node labels (`apoc.create.addLabels`); without it every node is only `__Node__`. You already run Neo4j and know its tooling (Browser, Cypher, GDS). |
| Ladybug / Kuzu (default) | Embedded, single writer, one machine, "not production" per the docs. Breaks requirement 3. |
| FalkorDB | Community adapter. It would merge graph and vectors in one store, but it is less mature in Cognee, and you have no operating experience with it. Not worth the risk for a personal memory. |
| Postgres graph | `postgres_demo`: demo only. |
| Neptune / Memgraph | Neptune is a cloud service (not self-hosted). Memgraph is a community adapter with no advantage over Neo4j here. |

Neo4j Community has a single database, and Cognee's per-dataset database isolation needs
Enterprise or Aura. So `ENABLE_BACKEND_ACCESS_CONTROL=false`, which is fine for a
single-user machine: datasets still separate the data logically.

### Vector + relational store: Postgres 17 + pgvector

Cognee cannot use Neo4j as its vector store (not a supported provider). pgvector is the
first-class server option (≥ 0.7.0, halfvec + HNSW indexes). Postgres also replaces
SQLite as the relational store, so one container covers both. The test boot ran
pgvector 1.0.0.

### Security

- Every port binds to `127.0.0.1` only.
- Turning access control off would also turn authentication off: the server answered
  `/api/v1/datasets` with **200 and no key** in the first test run. The compose file
  therefore sets `REQUIRE_AUTHENTICATION=true` explicitly. After that change: **401
  without a key, 200 with the key**.
- Secrets live in `cognee/.env` (git-ignored) and in each profile's `.env`.
- Telemetry is off (`TELEMETRY_DISABLED=1`).
- The plugin scrubs secrets before sending anything. The proposal adds a capture deny
  list for `aws` and `asm-exec` shell calls.

### Models

- **cognify LLM:** OpenRouter through Cognee's `custom` provider, with a cheap, fast
  model that is good at structured output. The exact model id is left to you
  (`LLM_MODEL` in `cognee/.env.example`).
- **Embeddings:** `openrouter/openai/text-embedding-3-small` (1536 dims), the documented
  Cognee + OpenRouter recipe. The fully local alternative (`fastembed`,
  `BAAI/bge-small-en-v1.5`, 384 dims) is in the example as a comment.
- **This choice is sticky:** changing the embedding model or dimensions later means
  rebuilding the vector store.

### Hermes-side settings (`cognee/hermes/cognee.json.example`)

| Setting | Value | Why (default in brackets) |
|---|---|---|
| `dataset` | `hermes` | One dataset shared by every Hermes profile, separate from the `agent_sessions` dataset that other Cognee plugins (Claude Code, Codex) default to. [`agent_sessions`] |
| `recall_mode` | `pinned` | Recall stays on `hermes`; no cross-dataset routing on every prompt. [`auto` on the default dataset] |
| `improve_background` | `true` | The documented right value for a remote server: the session-end graph build is submitted and Hermes exits. [`auto`] |
| `recall_budget` | `8` s | Bounds the per-prompt recall latency. [`20`] |
| `recall_context_chars` / `recall_passage_chars` | `8000` / `1500` | Keeps the injected memory block under ~2k tokens. [`12000` / `2000`] |
| `capture_deny_tools` | `terminal(aws:*)\|terminal(asm-exec:*)` | Never capture cloud or secret-exec shell calls. [empty] |
| `code_search_tool`, `code_graph_recall` | `false` | Code indexing is a separate concern (graphos covers it). Avoids an extra recall lane per prompt. [`true`] |
| `update_check` | `false` | No PyPI calls from the CLI. [`true`] |
| `COGNEE_PLUGIN_CITE_MEMORY` | `off` | The memory credit adds ~800 characters of LaTeX per credited answer to the stored history. [on] |

## Files in this change

| File | Purpose |
|---|---|
| `cognee/docker-compose.yml` | The stack: cognee 1.6.16, Neo4j 5.26 + APOC, pgvector/pg17, healthchecks, localhost ports 8020 / 7479 / 7692 / 5434 (these avoid the Neo4j ports already in use on this machine). |
| `cognee/.env.example` | Database secrets, default user, OpenRouter LLM + embeddings. |
| `cognee/scripts/init-pgvector.sql` | `CREATE EXTENSION vector`. |
| `cognee/scripts/mint-api-key.sh` | Logs in as the default user and mints the `COGNEE_API_KEY` for Hermes. |
| `cognee/hermes/cognee.json.example` | Plugin settings per profile (`$HERMES_HOME/cognee.json`). |
| `cognee/hermes/env.example` | Per-profile secrets (`$HERMES_HOME/.env`). |

## Verified (test boot, 2026-12-18, test secrets, stack torn down afterwards)

- All three containers became healthy, with no cognee restarts once the fixes below were
  in. Migrations were applied on Postgres (38 tables). `/health` reported
  `1.6.16-local`, `healthy`.
- The server resolved its backends to `graph neo4j bolt://neo4j:7687`, `vector pgvector`
  and `relational postgres`. `RETURN apoc.version()` returned `5.26.35`.
- `mint-api-key.sh` minted a key. `/api/v1/datasets` returned 401 without it and 200
  with it.
- Fixed during the test:
  - Cognee rejects `.local` e-mail domains for the default user, so it is now
    `hermes@example.com`.
  - The image stores data under `/cognee-storage`, not `/app/...`, so the volume now
    mounts there.
  - Authentication was off, so `REQUIRE_AUTHENTICATION=true` was added.

## Not verified yet

- A real `remember` → `cognify` → `recall` round trip. It needs the real OpenRouter key
  and spends tokens.
- The Hermes plugin against this server: `hermes plugins install cognee` +
  `hermes memory setup cognee`, then the "favorite editor" check from the plugin README.
- Compatibility of the catalog plugin (written against cognee 1.6.6) with a 1.6.16
  server. Remote mode does not apply the local-mode version check. If anything breaks,
  pin the image to `cognee/cognee:1.6.6`.

## Rollout (after approval)

1. `cp cognee/.env.example cognee/.env`, fill in the secrets and the OpenRouter key, then
   `docker compose -f cognee/docker-compose.yml up -d`.
2. `cognee/scripts/mint-api-key.sh` → the key.
3. On **one** pilot profile (e.g. `default`): `hermes plugins install cognee`, copy
   `cognee.json.example` → `$HERMES_HOME/cognee.json`, append `env.example` to
   `$HERMES_HOME/.env`, then set `memory.provider: cognee`. Run `hermes memory status`
   and `hermes cognee status`, plus the remember/recall check.
4. After a week of use, extend to the other profiles. The natural way is a follow-up to
   this repo's devenv module: a `hermes.memory.cognee` option that `hermes-agents-sync`
   applies to every declared agent (plugin install, `memory.provider`, `cognee.json`,
   `.env` keys).

## Open questions for the reviewer

1. **cognify model:** which OpenRouter model (cost vs graph quality)?
2. **Embeddings:** OpenRouter `text-embedding-3-small` (better recall, sends text out) or
   local `fastembed` (nothing leaves except the cognify LLM calls)? This must be decided
   before the first write.
3. **Sharing:** one `hermes` dataset for all profiles (proposed), or per-profile datasets
   for the work profiles (`solcoder-*`) vs personal ones (`money`, `perso-agent`)?
4. **Lifecycle:** keep the stack as a standalone compose project (proposed), or start it
   from devenv `processes`?
