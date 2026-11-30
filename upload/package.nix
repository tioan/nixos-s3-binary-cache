# s3-binary-cache-upload (upload.py) with rclone on its PATH. Nix is taken
# from the caller's PATH, so it is the Nix that runs the caller's store.
{
  lib,
  writers,
  makeWrapper,
  symlinkJoin,
  rclone,
}:

let
  script = writers.writePython3Bin "s3-binary-cache-upload" {
    flakeIgnore = [ "E501" ];
  } (builtins.readFile ./upload.py);
in
symlinkJoin {
  name = "s3-binary-cache-upload";
  paths = [ script ];
  nativeBuildInputs = [ makeWrapper ];
  postBuild = ''
    wrapProgram $out/bin/s3-binary-cache-upload --prefix PATH : ${lib.makeBinPath [ rclone ]}
  '';
  meta = {
    description = "Upload what a set of closures needs beyond cache.nixos.org to an S3 binary cache, and prune it";
    license = lib.licenses.mit;
    mainProgram = "s3-binary-cache-upload";
  };
}
