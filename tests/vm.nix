# The cache end to end, against a real Garage: `cache` runs Garage and the
# upload tool, `client` substitutes from the bucket through the module.
#
#   - only paths without an upstream signature are uploaded;
#   - the client's nix daemon fetches them with the module's credentials and
#     accepts them only with the trusted key's signature;
#   - --prune-days 0 removes what the current closures no longer reference;
#   - with Garage down, the reachability check drops the cache from the
#     substituters, and nixos-upgrade runs it first.
#
# The signing key in this directory is a throwaway key for this test only;
# the Garage keys and the other signing keys are made at run time.
{ pkgs, module }:
let
  bucket = "nix-cache";
  credentials = "/run/s3-binary-cache/credentials";

  # An input-addressed path, so the client needs a signature for it (a
  # content-addressed one would be accepted without).
  drv = pkgs.writeText "test-path.nix" ''
    { nonce }:
    derivation {
      name = "s3-binary-cache-test-''${nonce}";
      system = builtins.currentSystem;
      builder = "/bin/sh";
      args = [ "-c" "echo ''${nonce} > $out" ];
    }
  '';

  common = {
    nix.settings = {
      experimental-features = [ "nix-command" ];
      # No network in the VM: only the cache under test.
      substituters = pkgs.lib.mkForce [ ];
    };
  };
in
pkgs.testers.runNixOSTest {
  name = "s3-binary-cache";

  nodes.cache =
    { config, pkgs, ... }:
    {
      imports = [
        module
        common
      ];
      virtualisation.memorySize = 2048;
      environment.systemPackages = [
        config.services.s3BinaryCache.upload.package
        pkgs.rclone
      ];
      environment.etc."test-path.nix".source = drv;
      environment.etc."test-signing-key".source = ./test-signing-key;
      networking.firewall.allowedTCPPorts = [ 3900 ];

      services.garage = {
        enable = true;
        package = pkgs.garage_2;
        settings = {
          replication_factor = 1;
          db_engine = "sqlite";
          rpc_bind_addr = "127.0.0.1:3901";
          rpc_secret = "0000000000000000000000000000000000000000000000000000000000000000";
          s3_api = {
            s3_region = "garage";
            api_bind_addr = "0.0.0.0:3900";
          };
        };
      };
    };

  nodes.client =
    { config, pkgs, ... }:
    {
      imports = [
        module
        common
      ];
      services.s3BinaryCache = {
        enable = true;
        endpoint = "cache:3900";
        scheme = "http";
        inherit bucket;
        region = "garage";
        profile = "nix-cache";
        credentialsFile = credentials;
        publicKey = builtins.readFile ./test-signing-key.pub;
        alwaysAllowSubstitutes = true;
      };
      # The check's effect, printed instead of a rebuild.
      environment.systemPackages = [
        (pkgs.writeShellScriptBin "reachability" ''
          ${config.services.s3BinaryCache.reachabilityCheck}
          echo "NIX_CONFIG=''${NIX_CONFIG-}"
        '')
      ];
      # nixos-upgrade exists, so the check is put in front of it, but only
      # runs when the test starts it (and then fails: there is no flake).
      system.autoUpgrade = {
        enable = true;
        flake = "path:/nonexistent";
      };
      systemd.timers.nixos-upgrade.enable = pkgs.lib.mkForce false;
    };

  testScript = ''
    import re

    def field(label: str, text: str) -> str:
        m = re.search(label + r":\s*(\S+)", text)
        assert m is not None, f"no {label} in garage's output"
        return m.group(1)

    def key(name: str) -> tuple[str, str]:
        out = cache.succeed(f"garage key create {name}")
        return (field("Key ID", out), field("Secret key", out))

    def build(nonce: str) -> str:
        return cache.succeed(f"nix-build /etc/test-path.nix --argstr nonce {nonce} --no-out-link").strip()

    def rclone_env(rw) -> str:
        return ("RCLONE_CONFIG_NIXCACHE_TYPE=s3 RCLONE_CONFIG_NIXCACHE_PROVIDER=Other "
                "RCLONE_CONFIG_NIXCACHE_ENDPOINT=http://127.0.0.1:3900 RCLONE_CONFIG_NIXCACHE_REGION=garage "
                "RCLONE_CONFIG_NIXCACHE_FORCE_PATH_STYLE=true "
                f"RCLONE_CONFIG_NIXCACHE_ACCESS_KEY_ID={rw[0]} RCLONE_CONFIG_NIXCACHE_SECRET_ACCESS_KEY={rw[1]} ")

    def upload(rw, stage: str, key: str, days: int, *roots: str, extra: str = "") -> str:
        return cache.succeed(
            rclone_env(rw)
            + f"s3-binary-cache-upload --stage {stage} --remote nixcache:${bucket} --signing-key {key} "
            + f"--prune-days {days} {extra} {' '.join(roots)}")

    def rclone(rw, args: str) -> str:
        return cache.succeed(rclone_env(rw) + f"rclone --config /dev/null {args}")

    def objects(rw) -> set[str]:
        return set(rclone(rw, "lsf -R --files-only nixcache:${bucket}").split())

    def nar_of(stage: str, path: str) -> str:
        for line in cache.succeed(f"cat {stage}/{narinfo(path)}").splitlines():
            if line.startswith("URL: "):
                return line.removeprefix("URL: ")
        raise AssertionError(f"no URL in the narinfo of {path}")

    def narinfo(path: str) -> str:
        return path.removeprefix("/nix/store/").split("-", 1)[0] + ".narinfo"

    def fetch(path: str) -> str:
        # Through the daemon, so its environment (the credentials) is used;
        # root alone would open the store itself.
        return f"NIX_REMOTE=daemon nix-store --realise {path}"

    start_all()
    cache.wait_for_unit("garage.service")
    cache.wait_for_open_port(3901, "127.0.0.1")

    with subtest("Garage: the bucket, a read/write and a read-only key"):
        node = cache.succeed("garage node id -q").strip().split("@")[0]
        cache.succeed(f"garage layout assign -z dc1 -c 1G {node}")
        cache.succeed("garage layout apply --version 1")
        cache.succeed("garage bucket create ${bucket}")
        rw = key("cache-push")
        ro = key("cache-read")
        cache.succeed("garage bucket allow --read --write ${bucket} --key cache-push")
        cache.succeed("garage bucket allow --read ${bucket} --key cache-read")
        cache.wait_for_open_port(3900)
        client.succeed(
            f"install -D -m 0400 /dev/stdin ${credentials} <<'EOF'\n"
            f"[nix-cache]\naws_access_key_id = {ro[0]}\naws_secret_access_key = {ro[1]}\nEOF")

    with subtest("Only the path without an upstream signature is uploaded"):
        own = build("own")
        up = build("upstream")
        cache.succeed("nix key generate-secret --key-name upstream.example-1 > /root/upstream.sec")
        cache.succeed(f"nix store sign --key-file /root/upstream.sec {up}")
        out = upload(rw, "/var/lib/stage", "/etc/test-signing-key", 14, own, up,
                     extra="--upstream-key upstream.example-1")
        t.assertIn("2 paths in the closures, 1 not signed upstream", out)
        objs = objects(rw)
        t.assertIn(narinfo(own), objs)
        t.assertNotIn(narinfo(up), objs)
        t.assertIn("nix-cache-info", objs)
        t.assertIn(nar_of("/var/lib/stage", own), objs)
        t.assertIn("Priority: 50", rclone(rw, "cat nixcache:${bucket}/nix-cache-info"))

    with subtest("The client's daemon fetches it, signed with the trusted key"):
        client.fail(f"test -e {own}")
        client.succeed(fetch(own))
        t.assertIn("test-cache.example-1:", client.succeed(f"nix path-info --sigs {own}"))
        t.assertEqual(client.succeed(f"cat {own}").strip(), "own")

    with subtest("A path signed with another key is refused"):
        bad = build("badkey")
        cache.succeed("nix key generate-secret --key-name other.example-1 > /root/other.sec")
        upload(rw, "/var/lib/stage-other", "/root/other.sec", 14, bad)
        t.assertIn(narinfo(bad), objects(rw))
        client.fail(fetch(bad))
        client.fail(f"test -e {bad}")

    with subtest("--prune-days 14 keeps unreferenced objects, 0 deletes them"):
        new = build("new")
        upload(rw, "/var/lib/stage", "/etc/test-signing-key", 14, new)
        objs = objects(rw)
        for p in [own, bad, new]:
            t.assertIn(narinfo(p), objs)
        upload(rw, "/var/lib/stage", "/etc/test-signing-key", 0, new)
        objs = objects(rw)
        t.assertIn(narinfo(new), objs)
        t.assertNotIn(narinfo(own), objs)
        t.assertNotIn(narinfo(bad), objs)
        t.assertEqual({o for o in objs if o.startswith("nar/")}, {nar_of("/var/lib/stage", new)})

    with subtest("Cache up: the substituters stay as they are"):
        t.assertEqual(client.succeed("reachability 2>&1").strip().splitlines()[-1], "NIX_CONFIG=")

    with subtest("Cache down: the check drops it, and nixos-upgrade runs the check first"):
        cache.succeed("systemctl stop garage.service")
        out = client.succeed("reachability 2>&1")
        t.assertIn("nix-cache: http://cache:3900 unreachable", out)
        last = out.strip().splitlines()[-1]
        t.assertTrue(last.startswith("NIX_CONFIG=substituters ="), last)
        t.assertNotIn("s3://", last)
        client.fail("systemctl start nixos-upgrade.service")
        client.succeed("journalctl -u nixos-upgrade -o cat | grep -q 'nix-cache: http://cache:3900 unreachable'")
  '';
}
