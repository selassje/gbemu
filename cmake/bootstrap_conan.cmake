# Self-bootstraps Conan when the toolchain file a preset points at doesn't exist
# yet (fresh clone, or `builds/` was deleted/cleaned). Must be include()-d
# BEFORE project(), since CMAKE_TOOLCHAIN_FILE is only consulted there.

if(DEFINED CMAKE_TOOLCHAIN_FILE AND NOT EXISTS "${CMAKE_TOOLCHAIN_FILE}")
  message(
    STATUS
      "Conan toolchain not found at ${CMAKE_TOOLCHAIN_FILE} - bootstrapping via 'conan install'"
  )

  get_filename_component(CONAN_OUTPUT_DIR "${CMAKE_TOOLCHAIN_FILE}" DIRECTORY)
  get_filename_component(CMAKE_BIN_DIR "${CMAKE_COMMAND}" DIRECTORY)

  # Multi-config generators (e.g. the Visual Studio presets) don't set
  # CMAKE_BUILD_TYPE at all - CMAKE_CONFIGURATION_TYPES is what the preset sets
  # instead, so fall back to that (its first entry, for presets that restrict it
  # to a single configuration) before defaulting to Debug.
  set(CONAN_BUILD_TYPE "Debug")
  if(CMAKE_BUILD_TYPE)
    set(CONAN_BUILD_TYPE "${CMAKE_BUILD_TYPE}")
  elseif(CMAKE_CONFIGURATION_TYPES)
    list(GET CMAKE_CONFIGURATION_TYPES 0 CONAN_BUILD_TYPE)
  endif()

  set(CONAN_INSTALL_ARGS
      --build=missing
      -s
      build_type=${CONAN_BUILD_TYPE}
      -of
      "${CONAN_OUTPUT_DIR}"
      # We drive CMake ourselves via our own explicit CMakePresets.json; without
      # this, CMakeToolchain also writes a "conan-debug" preset into the shared
      # root CMakeUserPresets.json on every install, which clutters CMake Tools'
      # preset picker and collides when multiple presets/output folders write to
      # that same shared file in one session.
      -c
      tools.cmake.cmaketoolchain:user_presets=
      # Unlike libgbemu, this repo depends on sdl (via SDL3), whose Conan recipe
      # pulls in Linux system packages (X11/Wayland/EGL/ALSA dev headers)
      # through several transitive *_system_requirements() hooks when no
      # prebuilt binary matches - those default to only *checking* for the
      # packages and erroring if absent, so let Conan actually install them
      # itself (works out of the box on GitHub Actions' passwordless-sudo
      # runners; on a dev machine without passwordless sudo this may still
      # prompt/fail, in which case install the reported packages manually and
      # reconfigure).
      -c
      tools.system.package_manager:mode=install
      # mode=install alone still runs apt-get unprefixed, which fails with a
      # permission error as the non-root CI runner user - this makes Conan
      # actually prepend sudo.
      -c
      tools.system.package_manager:sudo=True)

  # Ninja can't auto-discover cl.exe the way the Visual Studio generator can, so
  # Conan's CMakeToolchain needs to be told which generator it's for.
  if(CMAKE_GENERATOR STREQUAL "Ninja")
    list(APPEND CONAN_INSTALL_ARGS -c
         tools.cmake.cmaketoolchain:generator=Ninja)
  endif()

  # When configuring from an already-activated MSVC dev shell (CI's
  # setup-msvc-dev step, or a Developer PowerShell), make any Conan source build
  # use that same VS install and toolset. Otherwise Conan's own vcvars picks the
  # first VS 18 install vswhere reports and a generic -vcvars_ver=14.5, which
  # broke on CI runners with both a preinstalled VS 2026 and the separately
  # installed, toolset-pinned VSBuildTools ("VsDevCmd.bat encountered errors").
  if(CMAKE_HOST_WIN32 AND DEFINED ENV{VSINSTALLDIR})
    string(REPLACE "\\" "/" VS_INSTALL_DIR "$ENV{VSINSTALLDIR}")
    string(REGEX REPLACE "/$" "" VS_INSTALL_DIR "${VS_INSTALL_DIR}")
    list(APPEND CONAN_INSTALL_ARGS -c
         "tools.microsoft.msbuild:installation_path=${VS_INSTALL_DIR}")
    # VCToolsVersion is e.g. 14.52.37025: its second minor digit is the "update"
    # Conan appends to vcvars_ver (14.5 + 2 = 14.52).
    if("$ENV{VCToolsVersion}" MATCHES "^14\\.[0-9]([0-9])")
      list(APPEND CONAN_INSTALL_ARGS -c
           "tools.microsoft:msvc_update=${CMAKE_MATCH_1}")
    endif()
  endif()

  # A preset that wants clang sets CXX/CC in its "environment" block as a hint
  # for us to read here; the actual compiler selection then comes from this conf
  # (see architecture memory: clang links fine against the same MSVC-built
  # Catch2, no separate binary needed).
  if(DEFINED ENV{CXX} AND "$ENV{CXX}" MATCHES "clang")
    list(
      APPEND
      CONAN_INSTALL_ARGS
      -c
      "tools.build:compiler_executables={\"c\": \"clang\", \"cpp\": \"clang++\"}"
    )
  endif()

  # ENABLE_LIBCXX presets build our own code against libc++ (-stdlib=libc++);
  # Catch2 must be built against the same stdlib or linking fails with an ABI
  # mismatch against the default profile's libstdc++11 build. libc++ isn't a
  # valid settings.compiler.libcxx value for compiler=gcc (the default profile's
  # detected compiler), so compiler/compiler.version must be overridden to clang
  # too, not just libcxx.
  if(ENABLE_LIBCXX)
    execute_process(COMMAND clang++ --version
                    OUTPUT_VARIABLE CLANG_VERSION_OUTPUT)
    string(REGEX MATCH "version ([0-9]+)" CLANG_VERSION_MATCH
                 "${CLANG_VERSION_OUTPUT}")
    list(
      APPEND
      CONAN_INSTALL_ARGS
      -s
      compiler=clang
      -s
      compiler.version=${CMAKE_MATCH_1}
      -s
      compiler.libcxx=libc++
      -s
      compiler.cppstd=gnu17)
  endif()

  # Conan may need to build a dependency (e.g. Catch2) from source, which shells
  # out to cmake itself; make sure it can find this same cmake even though it's
  # deliberately not on the persistent PATH.
  if(CMAKE_HOST_WIN32)
    set(PATH_LIST_SEP ";")
  else()
    set(PATH_LIST_SEP ":")
  endif()
  execute_process(
    COMMAND
      "${CMAKE_COMMAND}" -E env
      "PATH=${CMAKE_BIN_DIR}${PATH_LIST_SEP}$ENV{PATH}" conan install
      "${CMAKE_SOURCE_DIR}" ${CONAN_INSTALL_ARGS}
    RESULT_VARIABLE CONAN_INSTALL_RESULT)

  if(NOT CONAN_INSTALL_RESULT EQUAL 0)
    message(FATAL_ERROR "conan install failed (exit ${CONAN_INSTALL_RESULT}); "
                        "toolchain file still missing: ${CMAKE_TOOLCHAIN_FILE}")
  endif()

  if(NOT EXISTS "${CMAKE_TOOLCHAIN_FILE}")
    message(FATAL_ERROR "conan install ran but toolchain file still missing: "
                        "${CMAKE_TOOLCHAIN_FILE}")
  endif()
endif()
