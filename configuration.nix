{ config, pkgs, lib, inputs, ... }:
let
  # Who may mount what. The real list is kept out of this public repo: it lives
  # at ~/nixos-private/nfs-clients.nix and is read by absolute path, so every
  # rebuild needs --impure. See ./nfs-clients.example.nix for the format.
  nfsClients = import /home/julien/nixos-private/nfs-clients.nix;

  # Build one export's client list. fsid is required because /data and
  # /workspace are subvolumes of the same btrfs filesystem, so they share a
  # UUID and cannot otherwise be told apart; it identifies the export, and so
  # is the same for every client of that export. Read-write clients are
  # squashed to julien (UID 1000, group users) because a client's own user IDs
  # need not match the server's — macOS numbers its first user 501.
  nfsExport = fsid: clients:
    let
      base = [ "sync" "no_subtree_check" "fsid=${toString fsid}" ];
      entry = options: host: lib.nameValuePair host (options ++ base);
    in
    lib.listToAttrs (
      map (entry [ "rw" "all_squash" "anonuid=1000" "anongid=100" ]) (clients.rw or [ ])
      ++ map (entry [ "ro" ]) (clients.ro or [ ])
    );
in
{
  imports = [ ./hardware-configuration.nix ];

  # Bootloader (UEFI)
  boot.loader.systemd-boot.enable = true;
  # /boot is only 512M and each kernel+initrd is ~56M; keep it from filling up.
  boot.loader.systemd-boot.configurationLimit = 5;
  boot.loader.efi.canTouchEfiVariables = true;

  # Storage (btrfs)
  boot.supportedFilesystems.btrfs = true;

  fileSystems."/data" = {
    device = "/dev/disk/by-label/tank";
    fsType = "btrfs";
    options = [ "subvol=data" "compress=zstd" "noatime" ];
  };

  fileSystems."/workspace" = {
    device = "/dev/disk/by-label/tank";
    fsType = "btrfs";
    options = [ "subvol=workspace" "compress=zstd" "noatime" ];
  };

  # Scrub monthly. Only /data is listed: both mounts are the same filesystem,
  # and scrub works per filesystem, not per subvolume.
  services.btrfs.autoScrub = {
    enable = true;
    fileSystems = [ "/data" ];
  };

  # NFS. The client lists live in ~/nixos-private/nfs-clients.nix (see above).
  #
  # v3 is served alongside v4 because the macOS client does not reliably
  # complete an NFSv4 handshake: it connects to 2049 and then hangs, and since
  # NFS mounts are hard by default that wedges the whole machine. v3 needs
  # rpcbind plus mountd, statd and lockd, whose ports are normally random, so
  # they are pinned here to keep the firewall rules exact.
  services.nfs.server = {
    enable = true;
    exports = {
      "/data" = nfsExport 1 nfsClients.data;
      "/workspace" = nfsExport 2 nfsClients.workspace;
    };
    mountdPort = 4002;
    statdPort = 4000;
    lockdPort = 4001;
  };

  networking.firewall = {
    # 111 rpcbind, 2049 nfsd, 4000 statd, 4001 lockd, 4002 mountd
    allowedTCPPorts = [ 111 2049 4000 4001 4002 ];
    allowedUDPPorts = [ 111 2049 4000 4001 4002 ];
  };

  # Both mount points are root-owned after mkfs, which would leave the rw
  # exports unwritable: NFS maps a client's root to nobody by default.
  systemd.tmpfiles.rules = [
    "d /data 0755 julien users -"
    "d /workspace 0755 julien users -"
  ];

  # Hostname and time
  networking.hostName = "server";
  time.timeZone = "Europe/Zurich";

  users.users.julien = {
    isNormalUser = true;
    extraGroups = [ "wheel" "plugdev" "dialout" "audio" ];
  };

  # Debug probes (STLink etc.) for probe-rs. Its udev rules give the device to
  # group plugdev; the uaccess tag alone only covers local seat logins, not SSH.
  # NixOS does not create plugdev, so it is declared here.
  users.groups.plugdev = { };
  services.udev.packages = [ pkgs.probe-rs-tools ];

  # SSH
  services.openssh = {
    enable = true;
    settings.PasswordAuthentication = false;
  };

  # Tailscale. SSH and NFS need nothing extra: port 22 and the NFS ports above
  # are open on every interface, tailscale0 included. NFS still authorises by
  # source address, so a client mounting over the tailnet must be listed in
  # nfs-clients.nix by its 100.x address. openFirewall opens UDP 41641 so peers
  # can connect directly rather than through a DERP relay.
  #
  # The server is also offered as an exit node, so a device on the tailnet can
  # send all its internet traffic through it, like a VPN. useRoutingFeatures
  # "server" turns on IP forwarding and loosens reverse-path filtering, which
  # forwarding needs. The advertisement must still be approved once in the
  # Tailscale admin console (Machines > server > Edit route settings).
  services.tailscale = {
    enable = true;
    openFirewall = true;
    useRoutingFeatures = "server";
    extraSetFlags = [ "--advertise-exit-node" ];
  };

  # mDNS
  services.avahi = {
    enable = true;
    nssmdns4 = true;
    publish = {
      enable = true;
      addresses = true;
    };
  };

  # Flake
  nix.settings.experimental-features = [ "nix-command" "flakes" ];

  # Disk space. / is only 59G and the system closure is ~14G, so an update that
  # rebuilds most of it can fill the disk mid-build. When free space drops
  # below min-free during a build, the daemon collects garbage until max-free is
  # free. That only reaches unreferenced store paths: old generations stay until
  # update.sh deletes them. optimise hard-links identical files in the store.
  nix.settings.min-free = 2 * 1024 * 1024 * 1024;
  nix.settings.max-free = 8 * 1024 * 1024 * 1024;
  nix.optimise.automatic = true;

  # Claude
  nixpkgs.config.allowUnfreePredicate = pkg:
    builtins.elem (lib.getName pkg) [ "claude" ];

  # Rust. rust-overlay provides pkgs.rust-bin, pinned through flake.lock, so the
  # toolchain moves only when ./update.sh updates the input.
  nixpkgs.overlays = [ inputs.rust-overlay.overlays.default ];

  # bin/claude-rc appends everything `claude remote-control` draws to its log,
  # and the screen is redrawn constantly: it reached 7G in a month. Cap it.
  # copytruncate because the writer keeps the file open; logrotate runs hourly.
  services.logrotate.settings.claude-rc = {
    files = "/home/julien/.local/state/claude-rc/claude-rc.log";
    su = "julien users";
    size = "50M";
    rotate = 1;
    copytruncate = true;
    compress = true;
    missingok = true;
    notifempty = true;
  };

  # Put ~/.local/bin on PATH.
  environment.localBinInPath = true;

  environment.systemPackages = with pkgs; [
    git
    gh
    vim
    htop
    gcc
    python3
    (rust-bin.stable.latest.default.override {
      extensions = [ "rust-src" "rust-analyzer" ];
      targets = [ "thumbv7em-none-eabihf" ];
    })
    probe-rs-tools
    flip-link
    stm32flash
    librsvg
    nodejs
    marp-cli
    chromium
    poppler-utils
    pandoc
    texliveFull
    tectonic
    gnumake
    pkg-config
    alsa-lib
    wireviz
    kicad-small
    freerouting
  ]
    ++ [
      inputs.claude-code.packages.${pkgs.stdenv.hostPlatform.system}.default
    ];

  # marp-cli looks for a Chrome binary; point it at the Nix one explicitly.
  environment.variables.CHROME_PATH = "${pkgs.chromium}/bin/chromium";

  # pkg-config only searches the paths listed here; system packages are not added to it.
  environment.variables.PKG_CONFIG_PATH = "${pkgs.alsa-lib.dev}/lib/pkgconfig";

  system.stateVersion = "26.05";
}
