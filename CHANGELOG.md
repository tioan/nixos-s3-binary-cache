# Changelog

## v0.1.0 – 2026-11-30

First release: a Nix binary cache in a plain S3 bucket for NixOS hosts.

- `nixosModules.default`: the bucket as a substituter next to cache.nixos.org, with its public key and the S3 read credentials for the nix daemon, and a check before `system.autoUpgrade` that leaves the cache out of that run when its endpoint does not answer.
- `packages.<system>.upload` (`s3-binary-cache-upload`): signs a set of closures into a local stage and uploads only the paths no upstream key has signed.
