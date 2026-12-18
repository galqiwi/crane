{
  crateNameFromCargoToml,
  findCargoFiles,
  lib,
  mkCargoDerivation,
  mkDummySrc,
  pkgsBuildBuild,
  vendorCargoDeps,
  vendorMultipleCargoDeps,
}:

{
  cargoExtraArgs ? "--locked",
  cargoPerCrateExtraArgs ? "",
  ...
}@args:
let
  inherit (builtins)
    attrValues
    concatStringsSep
    elem
    elemAt
    filter
    fromJSON
    fromTOML
    genericClosure
    head
    isAttrs
    isBool
    isList
    isString
    length
    listToAttrs
    mapAttrs
    match
    readFile
    removeAttrs
    toJSON
    ;

  inherit (lib)
    all
    any
    concatMapStrings
    concatMapStringsSep
    concatStrings
    filterAttrs
    groupBy
    hasPrefix
    imap0
    last
    mapAttrsToList
    nameValuePair
    optionalAttrs
    optionalString
    splitString
    unique
    ;

  dummyName = "crane-unit-dummy";

  cratesIoSources = [
    "registry+https://github.com/rust-lang/crates.io-index"
    "sparse+https://index.crates.io/"
  ];

  origSrc = if args.src._isLibCleanSourceWith or false then args.src.origSrc else args.src;

  lock =
    args.cargoLockParsed
      or (fromTOML (args.cargoLockContents or (readFile (args.cargoLock or (origSrc + "/Cargo.lock")))));

  rootToml = fromTOML (readFile (origSrc + "/Cargo.toml"));

  resolver =
    rootToml.workspace.resolver or rootToml.package.resolver or (
      {
        "2021" = "2";
        "2024" = "3";
      }
      .${toString (rootToml.package.edition or "")} or "1"
    );

  cargoConfigs = (findCargoFiles args.src).cargoConfigs;
  rootCargoConfig =
    concatMapStrings
      (
        n:
        optionalString (builtins.pathExists (origSrc + "/.cargo/${n}")) (
          readFile (origSrc + "/.cargo/${n}") + "\n"
        )
      )
      [
        "config.toml"
        "config"
      ];

  crateName = crateNameFromCargoToml args;
  pname = args.pname or crateName.pname;
  version = args.version or crateName.version;

  cleanedArgs = removeAttrs args [
    "cargoArtifacts"
    "cargoExtraArgs"
    "cargoLock"
    "cargoLockContents"
    "cargoLockParsed"
    "cargoPerCrateExtraArgs"
    "cargoVendorDir"
    "dummySrc"
    "outputHashes"
    "outputs"
    "overrideVendorCargoPackage"
    "overrideVendorGitCheckout"
    "patches"
    "pname"
    "registries"
    "src"
    "unitGraph"
    "unitGraphArgs"
    "version"
  ];

  unitGraphDrv = mkCargoDerivation (
    (filterAttrs (n: _: hasPrefix "CARGO_" n || n == "RUSTFLAGS") cleanedArgs)
    // (args.unitGraphArgs or { })
    // {
      inherit pname version;
      pnameSuffix = "-unit-graph";
      src = args.dummySrc or (mkDummySrc args);
      cargoArtifacts = null;
      cargoVendorDir = args.cargoVendorDir or (vendorCargoDeps args);
      doCheck = false;
      doInstallCargoArtifacts = false;
      buildPhaseCargoCommand = ''
        export RUSTC_BOOTSTRAP=1
        cargoWithProfile build ${cargoExtraArgs} --unit-graph -Z unstable-options >unit-graph.json
      '';
      nativeBuildInputs = [ pkgsBuildBuild.jq ];
      installPhaseCommand = ''
        jq -c '{roots, units: [.units[] | {pkg_id, mode, features, target: {kind: .target.kind}, dependencies: [.dependencies[] | {index}]}]}' unit-graph.json >$out
      '';
    }
  );

  unitGraph = args.unitGraph or unitGraphDrv;
  graph = fromJSON (builtins.unsafeDiscardStringContext (readFile unitGraph));

  parsePkgId =
    id:
    let
      legacy = match "([^ ]+) ([^ ]+) \\((.*)\\)" id;
      parts = splitString "#" id;
      source = head parts;
      fragment = last parts;
      nameVersion = match "(.*)@(.*)" fragment;
    in
    if legacy != null then
      {
        name = elemAt legacy 0;
        version = elemAt legacy 1;
        source = elemAt legacy 2;
      }
    else if nameVersion != null then
      {
        inherit source;
        name = elemAt nameVersion 0;
        version = elemAt nameVersion 1;
      }
    else
      {
        inherit source;
        name = baseNameOf (head (splitString "?" source));
        version = fragment;
      };

  keyOf = p: "${p.name}@${p.version}";

  units = imap0 (
    index: u:
    let
      pkg = parsePkgId u.pkg_id;
    in
    u
    // {
      inherit index;
      pkg = pkg // {
        key = keyOf pkg;
        isCratesIo = elem pkg.source cratesIoSources;
      };
    }
  ) graph.units;
  unitAt = elemAt units;

  isBuildScriptCompile = u: u.mode == "build" && elem "custom-build" u.target.kind;
  isProcMacro = u: elem "proc-macro" u.target.kind;
  isLib =
    u:
    u.mode == "build"
    && any (
      k:
      elem k [
        "lib"
        "rlib"
        "dylib"
        "cdylib"
        "staticlib"
        "proc-macro"
      ]
    ) u.target.kind;

  contexts = mapAttrs (_: xs: unique (map (x: x.context) xs)) (
    groupBy (x: toString x.index) (genericClosure {
      startSet = map (index: {
        key = "${toString index}:normal";
        inherit index;
        context = "normal";
      }) graph.roots;
      operator =
        x:
        let
          u = unitAt x.index;
          context = if isBuildScriptCompile u || isProcMacro u then "build" else x.context;
        in
        map (d: {
          key = "${toString d.index}:${context}";
          inherit (d) index;
          inherit context;
        }) u.dependencies;
    })
  );

  unitClosure =
    indices:
    map (x: unitAt x.key) (genericClosure {
      startSet = map (key: { inherit key; }) indices;
      operator = x: map (d: { key = d.index; }) (unitAt x.key).dependencies;
    });

  lockPackages = lock.package or [ ];
  lockByKey = listToAttrs (map (p: nameValuePair (keyOf p) p) lockPackages);
  lockByName = groupBy (p: p.name) lockPackages;
  resolveLockDep =
    s:
    let
      words = splitString " " s;
      name = head words;
    in
    if length words >= 2 then "${name}@${elemAt words 1}" else keyOf (head lockByName.${name});
  lockClosure =
    key:
    map (x: lockByKey.${x.key}) (genericClosure {
      startSet = [ { inherit key; } ];
      operator = x: map (d: { key = resolveLockDep d; }) (lockByKey.${x.key}.dependencies or [ ]);
    });

  isVendorable =
    key:
    lockByKey ? ${key} && lockByKey.${key} ? checksum && elem lockByKey.${key}.source cratesIoSources;

  toTOML =
    v:
    if isString v then
      toJSON v
    else if isBool v then
      (if v then "true" else "false")
    else if isList v then
      "[${concatMapStringsSep ", " toTOML v}]"
    else if isAttrs v then
      "{ ${concatStringsSep ", " (mapAttrsToList (k: x: "${toJSON k} = ${toTOML x}") v)} }"
    else
      toString v;

  profilesToml = concatStrings (
    mapAttrsToList (
      name: profile:
      "[profile.${toJSON name}]\n"
      + concatStrings (mapAttrsToList (k: v: "${toJSON k} = ${toTOML v}\n") profile)
    ) (rootToml.profile or { })
  );

  lockPackageToml =
    p:
    ''
      [[package]]
      name = ${toJSON p.name}
      version = ${toJSON p.version}
      source = ${toJSON p.source}
      checksum = ${toJSON p.checksum}
    ''
    + optionalString (p ? dependencies) ''
      dependencies = [${concatMapStringsSep ", " toJSON p.dependencies}]
    ''
    + "\n";

  packages = mapAttrs (
    key: ownUnits:
    let
      closure = unitClosure (map (u: u.index) ownUnits);
      lockPkgs = lockClosure key;
      supported =
        all (u: u.pkg.isCratesIo && isVendorable u.pkg.key) closure
        && all (p: isVendorable (keyOf p)) lockPkgs;

      declared = unique (
        lib.concatMap (
          u:
          map (context: {
            inherit context;
            inherit (u.pkg) name version;
            inherit (u) features;
          }) (if isProcMacro u then [ "normal" ] else contexts.${toString u.index} or [ ])
        ) (filter isLib closure)
      );
      aliases = listToAttrs (
        imap0 (i: k: nameValuePair k "d${toString i}") (unique (map keyOf declared))
      );
      dependencyLines =
        context:
        concatStrings (
          map (
            d:
            optionalString (d.context == context) ''
              ${aliases.${keyOf d}} = { package = ${toJSON d.name}, version = ${toJSON "=${d.version}"}, default-features = false, features = ${toTOML d.features} }
            ''
          ) declared
        );
    in
    {
      inherit supported;
      inherit (head ownUnits) pkg;
      depKeys = unique (filter (k: k != key) (map (u: u.pkg.key) closure));
      vendorDir = vendorMultipleCargoDeps (
        {
          inherit cargoConfigs;
          cargoLockParsedList = [ { package = lockPkgs; } ];
          overrideVendorCargoPackage = args.overrideVendorCargoPackage or (_: drv: drv);
        }
        // optionalAttrs (args ? registries) { inherit (args) registries; }
      );
      cargoToml = ''
        [package]
        name = "${dummyName}"
        version = "0.0.0"
        edition = "2021"
        build = "build.rs"

        [workspace]
        resolver = ${toJSON resolver}

        [dependencies]
        ${dependencyLines "normal"}
        [build-dependencies]
        ${dependencyLines "build"}
        ${profilesToml}
      '';
      cargoLock = ''
        version = ${toString (lock.version or 3)}

        ${concatMapStrings lockPackageToml lockPkgs}
      '';
    }
  ) (groupBy (u: u.pkg.key) (filter (u: u.pkg.isCratesIo) units));

  mkCrate =
    _: info:
    mkCargoDerivation (
      cleanedArgs
      // {
        pname = "cargo-crate-${info.pkg.name}";
        inherit (info.pkg) version;

        cargoArtifacts = null;
        cargoVendorDir = info.vendorDir;
        craneStableVendorDir = "1";
        cranePerCrate = "1";
        cranePerCrateArtifacts = map (k: perCrate.${k}) info.depKeys;

        craneUnitCargoToml = info.cargoToml;
        craneUnitCargoLock = info.cargoLock;
        craneUnitCargoConfig = rootCargoConfig;
        passAsFile = (args.passAsFile or [ ]) ++ [
          "craneUnitCargoToml"
          "craneUnitCargoLock"
          "craneUnitCargoConfig"
        ];

        unpackPhase = ''
          runHook preUnpack
          mkdir -p source/src source/.cargo
          cp "$craneUnitCargoTomlPath" source/Cargo.toml
          cp "$craneUnitCargoLockPath" source/Cargo.lock
          if [ -s "$craneUnitCargoConfigPath" ]; then
            cp "$craneUnitCargoConfigPath" source/.cargo/config.toml
          fi
          echo 'fn main() {}' >source/build.rs
          touch source/src/lib.rs
          sourceRoot=source
          runHook postUnpack
        '';

        doCheck = false;
        dontFixup = true;
        doInstallCargoArtifacts = true;
        installCargoArtifactsMode = "use-per-crate";

        buildPhaseCargoCommand = ''
          cranePerCrateStatus=0
          cargoWithProfile build --offline ${cargoPerCrateExtraArgs} 2>&1 | tee "$NIX_BUILD_TOP/.crane-per-crate.log" || cranePerCrateStatus=$?
          if [ "$cranePerCrateStatus" != 0 ]; then
            grep -q 'is not writeable' "$NIX_BUILD_TOP/.crane-per-crate.log" || exit "$cranePerCrateStatus"
            materializeInheritedCargoArtifacts
            cargoWithProfile build --offline ${cargoPerCrateExtraArgs}
          fi
        '';

        env = (args.env or { }) // {
          CRANE_BUILD_DEPS_ONLY = args.env.CRANE_BUILD_DEPS_ONLY or 1;
        };
      }
    );

  perCrate = mapAttrs mkCrate (filterAttrs (_: info: info.supported) packages);
in
(pkgsBuildBuild.writeTextFile {
  name = "${pname}-deps-${version}";
  destination = "/crane-artifact-list";
  text = concatMapStrings (drv: "${drv}\n") (attrValues perCrate);
}).overrideAttrs
  (old: {
    passthru = (old.passthru or { }) // {
      inherit perCrate unitGraph;
      unsupported = builtins.attrNames (filterAttrs (_: info: !info.supported) packages);
    };
  })
