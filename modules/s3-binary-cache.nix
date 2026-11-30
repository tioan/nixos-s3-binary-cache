# A Nix binary cache in a plain S3 bucket, read by NixOS hosts next to
# cache.nixos.org: the substituter, its public key and the S3 credentials for
# the nix daemon, and a check before the nightly upgrade that leaves the cache
# out when its endpoint does not answer. The bucket is filled by the upload
# tool (upload/, services.s3BinaryCache.upload.package); there is no
# server besides the S3 service itself.
{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.services.s3BinaryCache;

  # retry-attempts from Nix 2.35 on (per-store retry settings): a lookup with
  # the endpoint unreachable gives up after that many connect-timeouts
  # instead of filetransfer-retry-attempts (default 5, formerly
  # download-attempts) of them, so a rebuild outside the nightly upgrade -
  # which skips the cache outright, see reachabilityCheck - does not wait
  # ~30 s per lookup either. Older Nix would not know the parameter.
  retryParam = lib.optionalString (
    cfg.retryAttempts != null && lib.versionAtLeast config.nix.package.version "2.35"
  ) "&retry-attempts=${toString cfg.retryAttempts}";
  substituter =
    "s3://${cfg.bucket}?endpoint=${cfg.endpoint}"
    + lib.optionalString (cfg.scheme != "https") "&scheme=${cfg.scheme}"
    + "&region=${cfg.region}"
    + lib.optionalString (cfg.profile != null) "&profile=${cfg.profile}"
    + "&priority=${toString cfg.priority}${retryParam}";

  # Before the nightly rebuild: if the endpoint does not answer, run the
  # rebuild without this cache. Nix itself copes - one lookup fails after
  # filetransfer-retry-attempts x connect-timeout (~30 s; one connect-timeout
  # with retryAttempts), then it disables the cache for 60 s - but every
  # later lookup after those 60 s starts the wait again, and on a night with
  # many new paths there are hundreds. Any HTTP answer below 500 counts as
  # up: unauthenticated, an S3 service answers 403; 5xx (a proxy without the
  # service behind it) and no answer count as down. Only the substituter list
  # changes, never the trusted keys or require-sigs. NIX_CONFIG is read after
  # nix.conf, so this replaces the list (with its extra-substituters) for
  # nixos-rebuild and the nix it runs.
  otherSubstituters = lib.remove substituter (
    (config.nix.settings.substituters or [ ]) ++ (config.nix.settings.extra-substituters or [ ])
  );
  reachabilityCheck = ''
    code=$(${lib.getExe pkgs.curl} -s -o /dev/null -w '%{http_code}' --connect-timeout 5 \
      --max-time 10 --retry 1 --retry-delay 2 ${cfg.scheme}://${cfg.endpoint}/${cfg.bucket}/nix-cache-info || true)
    if [ "$code" -lt 100 ] || [ "$code" -ge 500 ]; then
      echo "nix-cache: ${cfg.scheme}://${cfg.endpoint} unreachable (HTTP $code), upgrading without the lab cache" >&2
      export NIX_CONFIG="substituters = ${toString otherSubstituters}"
    fi
  '';

  credentialsEnv = lib.optionalAttrs (cfg.credentialsFile != null) {
    AWS_SHARED_CREDENTIALS_FILE = cfg.credentialsFile;
  };
in
{
  options.services.s3BinaryCache = {
    enable = lib.mkEnableOption "the S3 binary cache as a substituter";

    endpoint = lib.mkOption {
      type = lib.types.str;
      example = "s3.example.org";
      description = ''
        Host (and port, if not the scheme's default) of the S3 service,
        without the scheme. Path-style addressing: the bucket is the first
        path component.
      '';
    };

    scheme = lib.mkOption {
      type = lib.types.enum [
        "https"
        "http"
      ];
      default = "https";
      description = "Scheme of the S3 endpoint; `http` only for a test or a trusted local link.";
    };

    bucket = lib.mkOption {
      type = lib.types.str;
      example = "nix-cache";
      description = "The bucket that holds the cache.";
    };

    region = lib.mkOption {
      type = lib.types.str;
      default = "us-east-1";
      example = "garage";
      description = "Region for the request signature (Garage: its `s3_region`, usually `garage`).";
    };

    profile = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "nix-cache";
      description = ''
        Profile in {option}`credentialsFile` holding the read key. null: the
        file's `default` profile.
      '';
    };

    credentialsFile = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "/root/.aws/credentials";
      description = ''
        AWS shared credentials file with a key that may read the bucket. Not
        created here - write it with your secret manager (see the README).
        Set as AWS_SHARED_CREDENTIALS_FILE for nix-daemon and nixos-upgrade;
        root's default location `/root/.aws/credentials` also serves a nix
        run as root outside the daemon. null: no credentials (a bucket that
        allows anonymous reads).
      '';
    };

    publicKey = lib.mkOption {
      type = lib.types.str;
      example = "cache.example.org-1:AbCdEf...=";
      description = "Public key the uploads are signed with; added to the trusted public keys.";
    };

    priority = lib.mkOption {
      type = lib.types.ints.unsigned;
      default = 50;
      description = ''
        Substituter priority (lower is asked first). The default comes after
        cache.nixos.org (40), so the common case does not depend on this
        cache, and a path it lacks costs one fast 404.
      '';
    };

    retryAttempts = lib.mkOption {
      type = lib.types.nullOr lib.types.ints.positive;
      default = 1;
      description = ''
        Per-store `retry-attempts` (Nix 2.35 and later; ignored before): how
        often a lookup is retried when the endpoint does not answer. null:
        Nix's default.
      '';
    };

    alwaysAllowSubstitutes = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Set Nix's `always-allow-substitutes`. Most of what a host builds
        beyond cache.nixos.org are small configuration derivations (units,
        etc files, writeText) marked `allowSubstitutes = false`, which Nix
        never looks up in any substituter - so every host builds them again.
        With this, they come from the cache like anything else. It changes
        only where a path may come from, not which signatures are accepted.
      '';
    };

    skipWhenUnreachable = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Before system.autoUpgrade's rebuild, ask the endpoint for
        `nix-cache-info`; when it does not answer (no HTTP answer, or 5xx),
        run that upgrade with the substituter list minus this cache.
      '';
    };

    reachabilityCheck = lib.mkOption {
      type = lib.types.lines;
      readOnly = true;
      default = reachabilityCheck;
      defaultText = lib.literalMD "the check described at {option}`skipWhenUnreachable`";
      description = ''
        The shell snippet of {option}`skipWhenUnreachable`, to put in front
        of another rebuild: it exports NIX_CONFIG when the cache is down.
      '';
    };

    upload.package = lib.mkOption {
      type = lib.types.package;
      default = pkgs.callPackage ../upload/package.nix { };
      defaultText = lib.literalExpression "pkgs.callPackage ../upload/package.nix { }";
      description = "The upload tool (`s3-binary-cache-upload --help`), for the unit that fills the bucket.";
    };
  };

  config = lib.mkIf cfg.enable {
    nix.settings = {
      extra-substituters = [ substituter ];
      extra-trusted-public-keys = [ cfg.publicKey ];
      # The cache down or in maintenance must not stall every build: give up
      # on a connection after 5 s (default: curl's own, minutes), and build
      # locally when a substituter that listed a path fails to deliver it.
      connect-timeout = lib.mkDefault 5;
      fallback = lib.mkDefault true;
      always-allow-substitutes = lib.mkIf cfg.alwaysAllowSubstitutes true;
    };

    systemd.services.nix-daemon.environment = credentialsEnv;
    systemd.services.nixos-upgrade = lib.mkIf config.system.autoUpgrade.enable {
      environment = credentialsEnv;
      # Ahead of system.autoUpgrade's own script, in the same shell, so the
      # export reaches nixos-rebuild.
      script = lib.mkIf cfg.skipWhenUnreachable (lib.mkBefore reachabilityCheck);
    };
  };
}
