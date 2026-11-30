# nixos-s3-binary-cache

A Nix binary cache in a plain S3 bucket for NixOS hosts, with no server of
its own besides the S3 service (Garage, MinIO, AWS S3, ...):

- **`nixosModules.default`** – the hosts' side: the bucket as a substituter
  next to cache.nixos.org, its public key, the S3 read credentials for the
  nix daemon, and a check before `system.autoUpgrade` that leaves the cache
  out of that run when its endpoint does not answer.
- **`packages.<system>.upload`** (`s3-binary-cache-upload`) – the builder's
  side: signs a set of closures into a local stage and uploads only the paths
  no upstream key (by default `cache.nixos.org-1`) has signed, i.e. what this
  host built itself. Then it prunes the bucket, but only objects older than
  `--prune-days`, so hosts still on the previous configuration keep finding
  theirs.

What fills the bucket and when is up to you: a nightly unit that builds your
hosts' toplevels and calls the upload with them is the intended use.

## When this, when something else

| | server | upload filter | garbage collection |
|---|---|---|---|
| this | none (plain S3) | skips upstream-signed paths | by age, against the current closures |
| `nix copy --to s3://…` | none | none – whole closures | none |
| [Attic](https://github.com/zhaofengli/attic) (`services.atticd`) | atticd + database | skips upstream paths | LRU / retention |
| [niks3](https://github.com/Mic92/niks3) | niks3-server + PostgreSQL | not checked | reference-tracking GC |
| harmonia, nix-serve, ncps | serve a store / proxy | – | the store's own GC |

Choose Attic or niks3 for many writers, multi-tenant caches or exact GC.
This flake fits one builder, a handful of hosts and an S3 service you
already run.

## Requirements

- Nix 2.34 or later where the upload runs (`nix path-info --json-format`),
  with the `nix-command` experimental feature.
- An S3 service with path-style addressing, a bucket, a key that may read it
  (every host) and one that may write it (the builder).
- A signing key pair: `nix key generate-secret --key-name cache.example.org-1`.

## Hosts

```nix
{
  inputs.s3-binary-cache.url = "github:tioan/nixos-s3-binary-cache";
  inputs.s3-binary-cache.inputs.nixpkgs.follows = "nixpkgs";
}
```

```nix
{ config, inputs, ... }:
{
  imports = [ inputs.s3-binary-cache.nixosModules.default ];

  services.s3BinaryCache = {
    enable = true;
    endpoint = "s3.example.org";
    bucket = "nix-cache";
    region = "garage";
    profile = "nix-cache";
    credentialsFile = "/root/.aws/credentials";
    publicKey = "cache.example.org-1:AbCdEf...=";
    alwaysAllowSubstitutes = true;
  };

  # The read key, written by your secret manager - here sops-nix.
  sops.templates."s3-binary-cache-credentials" = {
    path = "/root/.aws/credentials";
    mode = "0400";
    content = ''
      [nix-cache]
      aws_access_key_id = ${config.sops.placeholder.cache_read_key_id}
      aws_secret_access_key = ${config.sops.placeholder.cache_read_secret_key}
    '';
  };
}
```

`/root/.aws/credentials` is root's default location, so a `nixos-rebuild`
run by hand as root (which opens the store itself instead of going through
the daemon) finds the key as well.

### Options (`services.s3BinaryCache`)

| option | default | |
|---|---|---|
| `enable` | `false` | add the substituter, the key and the credentials |
| `endpoint` | – | host[:port] of the S3 service, no scheme |
| `scheme` | `"https"` | `"http"` only for tests or a trusted link |
| `bucket` | – | |
| `region` | `"us-east-1"` | for the request signature (Garage: `garage`) |
| `profile` | `null` | profile in `credentialsFile`; `null`: `default` |
| `credentialsFile` | `null` | AWS shared credentials file, set as `AWS_SHARED_CREDENTIALS_FILE` for `nix-daemon` and `nixos-upgrade` |
| `publicKey` | – | added to `trusted-public-keys` |
| `priority` | `50` | after cache.nixos.org (40) |
| `retryAttempts` | `1` | per-store `retry-attempts`, Nix 2.35 and later |
| `alwaysAllowSubstitutes` | `false` | also substitute derivations marked `allowSubstitutes = false` (units, etc files, `writeText`) – most of what a host would otherwise build again |
| `skipWhenUnreachable` | `true` | before `system.autoUpgrade`'s rebuild, drop the cache from that run's substituters when `nix-cache-info` gets no answer or a 5xx |
| `reachabilityCheck` | read-only | the check as a shell snippet, for other rebuild scripts; it exports `NIX_CONFIG` when the cache is down |
| `upload.package` | built with your nixpkgs | `s3-binary-cache-upload` |

The module also sets `connect-timeout = 5` and `fallback = true` (both
`mkDefault`), so a cache that is down or slow does not stall builds.

**Why the reachability check:** with the endpoint unreachable, every lookup
waits for the connect timeout and its retries before Nix disables the cache
for 60 s – and on a night with hundreds of new paths, that repeats. Any HTTP
answer below 500 counts as up (unauthenticated, S3 answers 403). Only the
substituter list changes; trusted keys and `require-sigs` stay as they are.

## The upload

```
s3-binary-cache-upload --stage DIR --remote REMOTE:BUCKET --signing-key FILE \
  --prune-days N [--upstream-key NAME]... [--priority N] STORE-PATH...
```

The rclone remote comes from environment variables, no config file is read:

```nix
systemd.services.cache-upload = {
  path = [ config.nix.package config.services.s3BinaryCache.upload.package ];
  environment = {
    RCLONE_CONFIG_CACHE_TYPE = "s3";
    RCLONE_CONFIG_CACHE_PROVIDER = "Other";
    RCLONE_CONFIG_CACHE_ENDPOINT = "https://s3.example.org";
    RCLONE_CONFIG_CACHE_REGION = "garage";
    RCLONE_CONFIG_CACHE_FORCE_PATH_STYLE = "true";
  };
  serviceConfig = {
    Type = "oneshot";
    # RCLONE_CONFIG_CACHE_ACCESS_KEY_ID=... and ..._SECRET_ACCESS_KEY=...
    EnvironmentFile = "/run/secrets/cache-push.env";
  };
  script = ''
    s3-binary-cache-upload --stage /var/lib/cache-upload/stage --remote cache:nix-cache \
      --signing-key /run/secrets/cache-signing-key --prune-days 14 \
      /run/current-system
  '';
};
```

What it does, in order:

1. `nix path-info --recursive` of the roots; a path counts as upstream when
   one of its signatures is from an `--upstream-key`.
2. `nix copy` of the closures to `file://DIR` (zstd, signed). The stage is
   incremental; paths no current closure references are removed from it.
3. rclone uploads the NARs, then the narinfos of the non-upstream paths, so
   no narinfo is ever visible without its NAR, and writes `nix-cache-info`.
4. Objects in the bucket the current closures do not reference are deleted
   once older than `--prune-days`: narinfos first, then NARs.

Keep the roots of the last upload alive (GC roots, e.g. `--out-link`) until
the hosts have fetched them. The bucket needs no lifecycle rule; one by age
would also delete what the hosts run right now.

## Tests

`checks.x86_64-linux.vm`: a NixOS VM test with a real Garage. One node
builds and uploads, the other substitutes through its nix daemon with the
module's credentials. Covered: only the path without an upstream signature
is uploaded; the client accepts a path signed with the trusted key and
refuses one signed with another; `--prune-days 14` keeps unreferenced
objects, `0` deletes them; with Garage stopped the check drops the cache
from the substituters, and `nixos-upgrade` runs it first.

`tests/test-signing-key` is a throwaway key for this test only.

`checks.<system>.upload` builds the tool (flake8 runs while building it).

```
nix flake check
nix build .#checks.x86_64-linux.vm -L
```

## Licence

MIT, see [LICENSE](LICENSE).
