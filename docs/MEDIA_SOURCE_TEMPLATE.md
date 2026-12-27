# Media source template

The staging profile `media-source-v1` allows text source catalogs and sets a 50 MiB limit. The limit counts each uncompressed Git object reachable from the candidate published heads and tags once. Working copies, indexes, cache directories, and physical pack sizes are measured separately. Legacy repositories retain their existing policies until a catalog administrator migrates them.

## Admission and rollout

A catalog administrator assigns the profile and its version in the trusted catalog. Repo-local rules can be more restrictive. Evaluate the complete candidate set of published refs using the same approved policy before committing a ref update. This applies to Git receive, HTTP and MCP changes, forge reconciliation, and peer replication. Use the same per-repository publication lock across those paths. Validate imported tips in staging before switching live references. Retain the last known good catalog revision and refs when a candidate cannot be validated.

The profile is staged. Assign no production repository to it until every route enforces the same rule and the fleet tests show that concurrent changes cannot jointly pass the ceiling. Existing large repos retain their refs and current write policies. Keep binary history outside the new clean source projects and retain a rollback reference for each cutover.

## Sample libraries

Preserve sample and preset IDs across migration. Inventory only authorized local assets and record the public redistribution basis before publishing. Store each eligible payload in Bunny and publish the same verified bytes through GitLab Pages CI, outside Relay Git history. Catalog metadata records the source and mirror URL, byte length, digest and rights basis. Confirm a Pages deployment fits its CI artifact and site limits before mirroring a full set. Clients verify bytes and can use the mirror when the primary is unavailable.

SongWalker's GitLab tree contains MP3 and RAW entries. The format inventory alone establishes neither a license nor an authorized local copy. SNESology's GitLab tree is a README stub and references a privately maintained full library. Locate the original allowed source before building its public manifest. Use synthetic fixtures to validate schema, routing, integrity, and fallback before admitting either public catalog.

### Build a sample manifest

Provide a reviewed JSON array. Each record has a stable `id`, a relative `path` to a local WAV or MP3 file, documented `provenance`, and a `redistribution_basis` covering public downloads. The builder writes JSON to stdout and leaves the input assets untouched.

```sh
python3 scripts/build-verified-sample-manifest.py reviewed-inventory.json /path/to/approved/assets \
  https://example.b-cdn.net/samples https://example.gitlab.io/sample-mirror \
  > verified-samples.json
```

Use the generated `audio` object in existing preset zones and retain their IDs. Publish the identical files at the listed paths on both origins. Exercise browser CORS and the actual loader against each origin before switching the catalog. The builder checks local files and inventory fields. Reviewers establish redistribution rights and verify the remote deployment.
