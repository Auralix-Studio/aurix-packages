#!/usr/bin/env bash
# Copiado sin cambios de termux/termux-packages (scripts/build-bootstraps.sh, Apache-2.0).
# La bifurcación de Termux para Google Play no lo incluye; Aurix lo necesita porque compila
# el sistema base desde las fuentes con su propio nombre de app (dev.auralix.kompila).
# shellcheck disable=SC2039,SC2059

# Title:         build-bootstrap.sh
# Description:   A script to build bootstrap archives for the termux-app
#                from local package sources instead of debs published in
#                apt repo like done by generate-bootstrap.sh. It allows
#                bootstrap archives to be easily built for (forked) termux
#                apps without having to publish an apt repo first.
# Usage:         run "build-bootstrap.sh --help"
version=0.1.0

set -e

export TERMUX_SCRIPTDIR=$(realpath "$(dirname "$(realpath "$0")")/../")
: "${TERMUX_TOPDIR:="$HOME/.termux-build"}"
. "${TERMUX_SCRIPTDIR}"/scripts/properties.sh
. "${TERMUX_SCRIPTDIR}"/scripts/build/termux_step_handle_buildarch.sh
: "${TERMUX_PACKAGE_MANAGER:="apt"}"

BOOTSTRAP_TMPDIR=$(mktemp -d "${TMPDIR:-/tmp}/bootstrap-tmp.XXXXXXXX")

# By default, bootstrap archives are compatible with Android >=7.0
# and <10.
BOOTSTRAP_ANDROID10_COMPATIBLE=false

# By default, bootstrap archives will be built for all architectures
# supported by Termux application.
# Override with option '--architectures'.
TERMUX_DEFAULT_ARCHITECTURES=("aarch64" "arm" "i686" "x86_64")
TERMUX_ARCHITECTURES=("${TERMUX_DEFAULT_ARCHITECTURES[@]}")

TERMUX_PACKAGES_DIRECTORY="/home/builder/termux-packages"
TERMUX_BUILT_DEBS_DIRECTORY="$TERMUX_PACKAGES_DIRECTORY/output"
TERMUX_BUILT_PACKAGES_DIRECTORY="/data/data/.built-packages"

IGNORE_BUILD_SCRIPT_NOT_FOUND_ERROR=1
FORCE_BUILD_PACKAGES=0

# A list of packages to build
declare -a PACKAGES=()

# A list of non-essential packages to build.
# By default it is empty, but can be filled with option '--add'.
declare -a ADDITIONAL_PACKAGES=()

# A list of already extracted packages
declare -a EXTRACTED_PACKAGES=()

# A list of options to pass to build-package.sh
declare -a BUILD_PACKAGE_OPTIONS=()

# Check for some important utilities that may not be available for
# some reason.
for cmd in ar awk curl grep gzip find sed tar xargs xz zip; do
	if [ -z "$(command -v $cmd)" ]; then
		echo "[!] Utility '$cmd' is not available in PATH."
		exit 1
	fi
done

# Build deb files for package and its dependencies deb from source for arch
build_package() {

	local return_value

	local TERMUX_ARCH="$1"
	local package_name="$2"

	local build_output

	# Build package from source
	# stderr will be redirected to stdout and both will be captured into variable and printed on screen
	cd "$TERMUX_PACKAGES_DIRECTORY"
	echo $'\n\n\n'"[*] Building '$package_name'..."
	exec 99>&1
	build_output="$("$TERMUX_PACKAGES_DIRECTORY"/build-package.sh "${BUILD_PACKAGE_OPTIONS[@]}" -a "$TERMUX_ARCH" "$package_name" 2>&1 | tee >(cat - >&99); exit ${PIPESTATUS[0]})";
	return_value=$?
	echo "[*] Building '$package_name' exited with exit code $return_value"
	exec 99>&-
	if [ $return_value -ne 0 ]; then
		echo "Failed to build package '$package_name' for arch '$TERMUX_ARCH'" 1>&2

		# Dependency packages may not have a build.sh, so we ignore the error.
		# A better way should be implemented to validate if its actually a dependency
		# and not a required package itself, by removing dependencies from PACKAGES array.
		if [[ $IGNORE_BUILD_SCRIPT_NOT_FOUND_ERROR == "1" ]] && [[ "$build_output" == *"No build.sh script at package dir"* ]]; then
			echo "Ignoring error 'No build.sh script at package dir'" 1>&2
			return 0
		fi
	fi

	return $return_value

}

# Aurix: en output/ quedan TODOS los .deb que se compilaron, incluidos los subpaquetes de lo que se pidió y las
# dependencias de éstos (git-svn -> subversion -> swig, python, doxygen; apt-transport-tor -> tor...). Meterlos
# todos daba un sistema base de 393 MB descomprimidos en vez de ~105 MB. Solo entra lo pedido y sus dependencias.
#
# DEB_DEPENDS[paquete]="Pre-Depends, Depends" de cada .deb compilado; WANTED_PACKAGES[paquete]=1 los que entran.
declare -A DEB_DEPENDS=()
declare -A WANTED_PACKAGES=()

# Valor de un campo del fichero «control» (texto por la entrada estándar), con sus líneas de continuación unidas.
# No se usa `dpkg-deb -f`: es estricto y aborta con algunos control de Termux (p. ej. libgnutls-dane:
# «field name 'Commandline' must be followed by colon»). Aquí una línea rara simplemente se ignora.
control_field() {

	awk -v field="$1" '
		BEGIN { prefix = field ":"; n = length(prefix); on = 0; out = "" }
		substr($0, 1, n) == prefix { v = substr($0, n + 1); sub(/^[ \t]+/, "", v); out = v; on = 1; next }
		/^[ \t]/ && on { w = $0; sub(/^[ \t]+/, "", w); out = out " " w; next }
		{ on = 0 }
		END { print out }
	'

}

# Lee el nombre y las dependencias de cada .deb compilado para la arquitectura. Extrae el «control» igual que
# extract_debs (ar + tar), que es lo que ya se sabe que funciona con estos .deb.
load_deb_dependencies() {

	local package_arch="$1"
	local deb name arch deps pre_deps control_dir

	DEB_DEPENDS=()
	control_dir="$(mktemp -d "$BOOTSTRAP_TMPDIR/control.XXXXXXXX")"
	for deb in "$TERMUX_BUILT_DEBS_DIRECTORY"/*.deb; do
		rm -rf "${control_dir:?}"/*
		if ! (cd "$control_dir" && { ar x "$deb" control.tar.xz 2>/dev/null || ar x "$deb" control.tar.gz; } && tar xf control.tar.*); then
			echo "[!] No se pudo leer el control de '$deb'." 1>&2
			return 1
		fi
		name="$(control_field Package < "$control_dir/control")"
		arch="$(control_field Architecture < "$control_dir/control")"
		if [[ -z "$name" ]]; then
			echo "[!] '$deb' no tiene campo Package." 1>&2
			return 1
		fi
		if [[ "$arch" != "$package_arch" && "$arch" != "all" ]]; then
			continue
		fi
		pre_deps="$(control_field Pre-Depends < "$control_dir/control")"
		deps="$(control_field Depends < "$control_dir/control")"
		DEB_DEPENDS["$name"]="${pre_deps:+$pre_deps, }$deps"
	done
	rm -rf "$control_dir"

}

# Rellena WANTED_PACKAGES con las raíces y, de forma transitiva, sus dependencias (usa DEB_DEPENDS).
# Alternativas "a | b": se toma la primera que se compiló. Una raíz que no se compiló es un error.
resolve_wanted_packages() {

	local -a pending=("$@")
	local -a dep_list=() alternatives=()
	local current dep alt deps
	local missing=0

	WANTED_PACKAGES=()
	while [ ${#pending[@]} -gt 0 ]; do
		current="${pending[${#pending[@]}-1]}"
		pending=("${pending[@]:0:${#pending[@]}-1}")

		if [[ -n "${WANTED_PACKAGES[$current]+x}" ]]; then
			continue
		fi
		if [[ -z "${DEB_DEPENDS[$current]+x}" ]]; then
			echo "[!] El paquete '$current' no se compiló (no hay .deb)." 1>&2
			missing=1
			continue
		fi
		WANTED_PACKAGES["$current"]=1

		deps="${DEB_DEPENDS[$current]}"
		IFS=',' read -ra dep_list <<< "$deps"
		for dep in "${dep_list[@]}"; do
			IFS='|' read -ra alternatives <<< "$dep"
			for alt in "${alternatives[@]}"; do
				alt="${alt%%(*}"       # sin la versión: "libx (>= 1.0)" -> "libx "
				alt="${alt//[[:space:]]/}"
				alt="${alt%%:*}"       # sin ":any"
				if [[ -n "$alt" && -n "${DEB_DEPENDS[$alt]+x}" ]]; then
					pending+=("$alt")
					break
				fi
			done
		done
	done

	return $missing

}

# Extract *.deb files to the bootstrap root.
extract_debs() {

	local package_arch="$1"
	local current_package_name
	local data_archive
	local control_archive
	local package_tmpdir
	local deb
	local file

	cd "$TERMUX_BUILT_DEBS_DIRECTORY"

	if [ -z "$(ls -A)" ]; then
		echo $'\n\n\n'"No debs found"
		return 1
	else
		echo $'\n\n\n'"Deb Files:"
		echo "\""
		ls
		echo "\""
	fi

	for deb in *.deb; do

		current_package_name="$(echo "$deb" | sed -E 's/^([^_]+).*/\1/' )"
		current_package_arch="$(echo "$deb" | sed -E 's/.*_(aarch64|all|arm|i686|x86_64).deb$/\1/' )"
		echo "current_package_name: '$current_package_name'"
		echo "current_package_arch: '$current_package_arch'"

		if [[ "$current_package_arch" != "$package_arch" ]] && [[ "$current_package_arch" != "all" ]]; then
			echo "[*] Skipping incompatible package '$deb' for target '$package_arch'..."
			continue
		fi

		if [[ "$current_package_name" == *"-static" ]]; then
			echo "[*] Skipping static package '$deb'..."
			continue
		fi

		if [[ -z "${WANTED_PACKAGES[$current_package_name]+x}" ]]; then
			echo "[*] Skipping '$current_package_name': no es un paquete pedido ni dependencia de uno..."
			continue
		fi

		if [[ " ${EXTRACTED_PACKAGES[*]} " == *" $current_package_name "* ]]; then
			echo "[*] Skipping already extracted package '$current_package_name'..."
			continue
		fi

		EXTRACTED_PACKAGES+=("$current_package_name")

		package_tmpdir="${BOOTSTRAP_PKGDIR}/${current_package_name}"
		mkdir -p "$package_tmpdir"
		rm -rf "$package_tmpdir"/*

		echo "[*] Extracting '$deb'..."
		(cd "$package_tmpdir"
			ar x "$TERMUX_BUILT_DEBS_DIRECTORY/$deb"

			# data.tar may have extension different from .xz
			if [ -f "./data.tar.xz" ]; then
				data_archive="data.tar.xz"
			elif [ -f "./data.tar.gz" ]; then
				data_archive="data.tar.gz"
			else
				echo "No data.tar.* found in '$deb'."
				return 1
			fi

			# Do same for control.tar.
			if [ -f "./control.tar.xz" ]; then
				control_archive="control.tar.xz"
			elif [ -f "./control.tar.gz" ]; then
				control_archive="control.tar.gz"
			else
				echo "No control.tar.* found in '$deb'."
				return 1
			fi

			# Extract files.
			tar xf "$data_archive" -C "$BOOTSTRAP_ROOTFS"

			if ! ${BOOTSTRAP_ANDROID10_COMPATIBLE}; then
				# Register extracted files.
				tar tf "$data_archive" | sed -E -e 's@^\./@/@' -e 's@^/$@/.@' -e 's@^([^./])@/\1@' > "${BOOTSTRAP_ROOTFS}/${TERMUX_PREFIX}/var/lib/dpkg/info/${current_package_name}.list"

				# Generate checksums (md5).
				tar xf "$data_archive"
				if [ -d data ]; then
					find data -type f -print0 | xargs -0 -r md5sum | sed 's@^\.$@@g' > "${BOOTSTRAP_ROOTFS}/${TERMUX_PREFIX}/var/lib/dpkg/info/${current_package_name}.md5sums"
				fi

				# Extract metadata.
				tar xf "$control_archive"
				{
					cat control
					echo "Status: install ok installed"
					echo
				} >> "${BOOTSTRAP_ROOTFS}/${TERMUX_PREFIX}/var/lib/dpkg/status"

				# Additional data: conffiles & scripts
				for file in conffiles postinst postrm preinst prerm; do
					if [ -f "${PWD}/${file}" ]; then
						cp "$file" "${BOOTSTRAP_ROOTFS}/${TERMUX_PREFIX}/var/lib/dpkg/info/${current_package_name}.${file}"
					fi
				done
			fi
		)
	done

}

# Add termux bootstrap second stage files
add_termux_bootstrap_second_stage_files() {

	local package_arch="$1"

	echo $'\n\n\n'"[*] Adding termux bootstrap second stage files..."

	mkdir -p "${BOOTSTRAP_ROOTFS}/${TERMUX_BOOTSTRAP__BOOTSTRAP_SECOND_STAGE_DIR}"
	mkdir -p "${BOOTSTRAP_ROOTFS}/${TERMUX__PREFIX__PROFILE_D_DIR}"
	sed -e "s|@TERMUX_PREFIX@|${TERMUX_PREFIX}|g" \
		-e "s|@TERMUX_BOOTSTRAP__BOOTSTRAP_SECOND_STAGE_DIR@|${TERMUX_BOOTSTRAP__BOOTSTRAP_SECOND_STAGE_DIR}|g" \
		-e "s|@TERMUX_BOOTSTRAP__BOOTSTRAP_SECOND_STAGE_ENTRY_POINT_SUBFILE@|${TERMUX_BOOTSTRAP__BOOTSTRAP_SECOND_STAGE_ENTRY_POINT_SUBFILE}|g" \
		-e "s|@TERMUX_PACKAGE_MANAGER@|${TERMUX_PACKAGE_MANAGER}|g" \
		-e "s|@TERMUX_PACKAGE_ARCH@|${package_arch}|g" \
		-e "s|@TERMUX_APP__NAME@|${TERMUX_APP__NAME}|g" \
		-e "s|@TERMUX_ENV__S_TERMUX@|${TERMUX_ENV__S_TERMUX}|g" \
		"$TERMUX_SCRIPTDIR/scripts/bootstrap/$TERMUX_BOOTSTRAP__BOOTSTRAP_SECOND_STAGE_ENTRY_POINT_SUBFILE" \
		> "${BOOTSTRAP_ROOTFS}/${TERMUX_BOOTSTRAP__BOOTSTRAP_SECOND_STAGE_DIR}/$TERMUX_BOOTSTRAP__BOOTSTRAP_SECOND_STAGE_ENTRY_POINT_SUBFILE"
	chmod 700 "${BOOTSTRAP_ROOTFS}/${TERMUX_BOOTSTRAP__BOOTSTRAP_SECOND_STAGE_DIR}/$TERMUX_BOOTSTRAP__BOOTSTRAP_SECOND_STAGE_ENTRY_POINT_SUBFILE"

	# TODO: Remove it when Termux app supports `pacman` bootstraps installation.
	sed -e "s|@TERMUX_PREFIX@|${TERMUX_PREFIX}|g" \
		-e "s|@TERMUX__PREFIX__PROFILE_D_DIR@|${TERMUX__PREFIX__PROFILE_D_DIR}|g" \
		-e "s|@TERMUX_BOOTSTRAP__BOOTSTRAP_SECOND_STAGE_DIR@|${TERMUX_BOOTSTRAP__BOOTSTRAP_SECOND_STAGE_DIR}|g" \
		-e "s|@TERMUX_BOOTSTRAP__BOOTSTRAP_SECOND_STAGE_ENTRY_POINT_SUBFILE@|${TERMUX_BOOTSTRAP__BOOTSTRAP_SECOND_STAGE_ENTRY_POINT_SUBFILE}|g" \
		"$TERMUX_SCRIPTDIR/scripts/bootstrap/01-termux-bootstrap-second-stage-fallback.sh" \
		> "${BOOTSTRAP_ROOTFS}/${TERMUX__PREFIX__PROFILE_D_DIR}/01-termux-bootstrap-second-stage-fallback.sh"
	chmod 600 "${BOOTSTRAP_ROOTFS}/${TERMUX__PREFIX__PROFILE_D_DIR}/01-termux-bootstrap-second-stage-fallback.sh"

}

# Final stage: generate bootstrap archive and place it to current
# working directory.
# Information about symlinks is stored in file SYMLINKS.txt.
create_bootstrap_archive() {

	echo $'\n\n\n'"[*] Creating 'bootstrap-${1}.zip'..."
	(cd "${BOOTSTRAP_ROOTFS}/${TERMUX_PREFIX}"
		# Aurix: recorte para el APK (el sistema base va dentro del paquete de la app). Fuera: páginas man e info,
		# cabeceras, bibliotecas estáticas (.a/.la) y la documentación que no sea de licencia. NO se tocan los textos de
		# licencia (copyright, COPYING*, LICENSE*, NOTICE*, AUTHORS* y share/LICENSES): GPL, LGPL y BSD exigen
		# distribuirlos con los binarios. Ahorra unos 32 MB al extraer y ~9 MB de descarga.
		rm -rf share/man share/info include
		find . \( -name '*.a' -o -name '*.la' \) -type f -delete
		# util-linux trae el módulo de Python de libmount; sin Python en el sistema base no sirve (y pide libpython).
		if [ ! -e bin/python3 ]; then
			rm -rf lib/python3*/site-packages/libmount
			find lib -maxdepth 3 -type d -path 'lib/python3*' -empty -delete 2>/dev/null || true
			find lib -maxdepth 1 -type d -name 'python3*' -empty -delete 2>/dev/null || true
		fi
		if [ -d share/doc ]; then
			find share/doc \( -type f -o -type l \) ! \( -iname 'copyright*' -o -iname 'copying*' -o -iname 'license*' -o -iname 'licence*' -o -iname 'notice*' -o -iname 'authors*' \) -delete
			find share/doc -type d -empty -delete
		fi

		# Aurix: avisar de rutas de Termux grabadas en lo que se ejecuta o se lee al arrancar (pasó con termux-tools:
		# login y profile.d apuntaban a /data/data/com.termux y fallaban con «Permission denied»).
		if [ "$TERMUX_APP__PACKAGE_NAME" != "com.termux" ]; then
			local leaked
			leaked="$(grep -rlI "/data/data/com\.termux/" bin etc libexec 2>/dev/null | sort || true)"
			if [ -n "$leaked" ]; then
				while read -r f; do echo "::warning title=Ruta com.termux en el sistema base (${1})::$f"; done <<< "$leaked"
			fi
		fi

		# Aurix: cada ELF debe encontrar sus bibliotecas dentro del sistema base o en Android. Pasó con libcurl, que
		# enlazaba libzstd sin declararlo: git clone https fallaba en el teléfono con «library not found».
		local readelf_bin
		readelf_bin="$(command -v readelf || command -v llvm-readelf || ls "${NDK:-/nonexistent}"/toolchains/llvm/prebuilt/*/bin/llvm-readelf 2>/dev/null | head -n 1 || true)"
		if [ -z "$readelf_bin" ]; then
			echo "::warning title=Sin readelf::No se comprobaron las bibliotecas del sistema base (${1})"
		else
			local android_libs=" libc.so libm.so libdl.so liblog.so libandroid.so libz.so libjnigraphics.so libEGL.so libGLESv1_CM.so libGLESv2.so libGLESv3.so libOpenSLES.so libOpenMAXAL.so libmediandk.so libcamera2ndk.so libvulkan.so libnativewindow.so libneuralnetworks.so libsync.so libaaudio.so libamidi.so libbinder_ndk.so libstdc++.so libicu.so "
			local missing_libs=0 elf lib
			while IFS= read -r -d '' elf; do
				head -c 4 "$elf" 2>/dev/null | grep -q $'\x7fELF' || continue
				while read -r lib; do
					[ -z "$lib" ] && continue
					[[ "$android_libs" == *" $lib "* ]] && continue
					[ -e "lib/$lib" ] || [ -L "lib/$lib" ] && continue
					echo "::error title=Biblioteca que falta en el sistema base (${1})::${elf#./} necesita $lib"
					missing_libs=1
				done < <("$readelf_bin" -d "$elf" 2>/dev/null | sed -n 's/.*(NEEDED).*\[\(.*\)\].*/\1/p')
			done < <(find ./bin ./lib ./libexec -type f -print0 2>/dev/null)
			if [ "$missing_libs" -ne 0 ]; then
				echo "[!] Faltan bibliotecas en el sistema base de ${1}: no se publica un sistema que no arranca." 1>&2
				exit 1
			fi
		fi

		# Do not store symlinks in bootstrap archive.
		# Instead, put all information to SYMLINKS.txt
		while read -r -d '' link; do
			echo "$(readlink "$link")←${link}" >> SYMLINKS.txt
			rm -f "$link"
		done < <(find . -type l -print0)

		zip -r9 "${BOOTSTRAP_TMPDIR}/bootstrap-${1}.zip" ./*
	) || return 1

	# AppArmor (scripts/profile-restricted.apparmor) solo deja escribir en output/, no en la raíz del repo.
	if ! mv -f "${BOOTSTRAP_TMPDIR}/bootstrap-${1}.zip" "$TERMUX_BUILT_DEBS_DIRECTORY/"; then
		echo "[!] No se pudo guardar bootstrap-${1}.zip en $TERMUX_BUILT_DEBS_DIRECTORY" 1>&2
		return 1
	fi

	echo "[*] Finished successfully (${1})."

}

set_build_bootstrap_traps() {

	#set traps for the build_bootstrap_trap itself
	trap 'build_bootstrap_trap' EXIT
	trap 'build_bootstrap_trap TERM' TERM
	trap 'build_bootstrap_trap INT' INT
	trap 'build_bootstrap_trap HUP' HUP
	trap 'build_bootstrap_trap QUIT' QUIT

	return 0

}

build_bootstrap_trap() {

	local build_bootstrap_trap_exit_code=$?
	trap - EXIT

	[ -h "$TERMUX_BUILT_PACKAGES_DIRECTORY" ] && rm -f "$TERMUX_BUILT_PACKAGES_DIRECTORY"
	[ -d "$BOOTSTRAP_TMPDIR" ] && rm -rf "$BOOTSTRAP_TMPDIR"

	[ -n "$1" ] && trap - "$1"; exit $build_bootstrap_trap_exit_code

}

show_usage() {

    cat <<'HELP_EOF'

build-bootstraps.sh is a script to build bootstrap archives for the
termux-app from local package sources instead of debs published in
apt repo like done by generate-bootstrap.sh. It allows bootstrap archives
to be easily built for (forked) termux apps without having to publish
an apt repo first.


Usage:
  build-bootstraps.sh [command_options]


Available command_options:
  [ -h  | --help ]             Display this help screen
  [ -f ]             Force build even if packages have already been built.
  [ --android10 ]
                     Generate bootstrap archives for Android 10+ for
                     apk packaging system.
  [ -a | --add <packages> ]
                     Additional packages to include into bootstrap archive.
                     Multiple packages should be passed as comma-separated list.
  [ --architectures <architectures> ]
                     Override default list of architectures for which bootstrap
                     archives will be created. Multiple architectures should be
                     passed as comma-separated list.


The package name/prefix that the bootstrap is built for is defined by
TERMUX_APP_PACKAGE in 'scrips/properties.sh'. It defaults to 'com.termux'.
If package name is changed, make sure to run
`./scripts/run-docker.sh ./clean.sh` or pass '-f' to force rebuild of packages.

### Examples

Build default bootstrap archives for all supported archs:
./scripts/run-docker.sh ./scripts/build-bootstraps.sh &> build.log

Build default bootstrap archive for aarch64 arch only:
./scripts/run-docker.sh ./scripts/build-bootstraps.sh --architectures aarch64 &> build.log

Build bootstrap archive with additionall openssh package for aarch64 arch only:
./scripts/run-docker.sh ./scripts/build-bootstraps.sh --architectures aarch64 --add openssh &> build.log
HELP_EOF

echo $'\n'"TERMUX_APP_PACKAGE: \"$TERMUX_APP_PACKAGE\""
echo "TERMUX_PREFIX: \"${TERMUX_PREFIX[*]}\""
echo "TERMUX_ARCHITECTURES: \"${TERMUX_ARCHITECTURES[*]}\""

}

main() {

	local return_value

	while (($# > 0)); do
		case "$1" in
			-h|--help)
				show_usage
				return 0
				;;
			--android10)
				BOOTSTRAP_ANDROID10_COMPATIBLE=true
				;;
			-a|--add)
				if [ $# -gt 1 ] && [ -n "$2" ] && [[ $2 != -* ]]; then
					for pkg in $(echo "$2" | tr ',' ' '); do
						ADDITIONAL_PACKAGES+=("$pkg")
					done
					unset pkg
					shift 1
				else
					echo "[!] Option '--add' requires an argument." 1>&2
					show_usage
					return 1
				fi
				;;
			--architectures)
				if [ $# -gt 1 ] && [ -n "$2" ] && [[ $2 != -* ]]; then
					TERMUX_ARCHITECTURES=()
					for arch in $(echo "$2" | tr ',' ' '); do
						TERMUX_ARCHITECTURES+=("$arch")
					done
					unset arch
					shift 1
				else
					echo "[!] Option '--architectures' requires an argument." 1>&2
					show_usage
					return 1
				fi
				;;
			-f)
				BUILD_PACKAGE_OPTIONS+=("-f")
				FORCE_BUILD_PACKAGES=1
				;;
			*)
				echo "[!] Got unknown option '$1'" 1>&2
				show_usage
				return 1
				;;
		esac
		shift 1
	done

	set_build_bootstrap_traps

	for TERMUX_ARCH in "${TERMUX_ARCHITECTURES[@]}"; do
		if [[ " ${TERMUX_DEFAULT_ARCHITECTURES[*]} " != *" $TERMUX_ARCH "* ]]; then
			echo "Unsupported architecture '$TERMUX_ARCH' for in architectures list: '${TERMUX_ARCHITECTURES[*]}'" 1>&2
			echo "Supported architectures: '${TERMUX_DEFAULT_ARCHITECTURES[*]}'" 1>&2
			return 1
		fi
	done

	for TERMUX_ARCH in "${TERMUX_ARCHITECTURES[@]}"; do
		termux_step_handle_buildarch

		if [[ $FORCE_BUILD_PACKAGES == "1" ]]; then
			rm -f "$TERMUX_BUILT_PACKAGES_DIRECTORY_FOR_ARCH"/*
			rm -f "$TERMUX_BUILT_DEBS_DIRECTORY"/*
		fi

		BOOTSTRAP_ROOTFS="$BOOTSTRAP_TMPDIR/rootfs-${TERMUX_ARCH}"
		BOOTSTRAP_PKGDIR="$BOOTSTRAP_TMPDIR/packages-${TERMUX_ARCH}"

		# Create initial directories for $TERMUX_PREFIX
		if ! ${BOOTSTRAP_ANDROID10_COMPATIBLE}; then
			mkdir -p "${BOOTSTRAP_ROOTFS}/${TERMUX_PREFIX}/etc/apt/apt.conf.d"
			mkdir -p "${BOOTSTRAP_ROOTFS}/${TERMUX_PREFIX}/etc/apt/preferences.d"
			mkdir -p "${BOOTSTRAP_ROOTFS}/${TERMUX_PREFIX}/var/lib/dpkg/info"
			mkdir -p "${BOOTSTRAP_ROOTFS}/${TERMUX_PREFIX}/var/lib/dpkg/triggers"
			mkdir -p "${BOOTSTRAP_ROOTFS}/${TERMUX_PREFIX}/var/lib/dpkg/updates"
			mkdir -p "${BOOTSTRAP_ROOTFS}/${TERMUX_PREFIX}/var/log/apt"
			touch "${BOOTSTRAP_ROOTFS}/${TERMUX_PREFIX}/var/lib/dpkg/available"
			touch "${BOOTSTRAP_ROOTFS}/${TERMUX_PREFIX}/var/lib/dpkg/status"
		fi
		mkdir -p "${BOOTSTRAP_ROOTFS}/${TERMUX_PREFIX}/tmp"



		PACKAGES=()
		EXTRACTED_PACKAGES=()

		# Package manager.
		if ! ${BOOTSTRAP_ANDROID10_COMPATIBLE}; then
			PACKAGES+=("apt")
		fi

		# Core utilities.
		PACKAGES+=("bash") # Used by `termux-bootstrap-second-stage.sh`
		PACKAGES+=("libbz2") # Produces both libbz2 and bzip2 subpackage
		# Aurix: sin command-not-found. Su lista de comandos se genera con el nombre del repositorio de
		# Termux ("termux-main") y no compila con un repositorio propio; es opcional (solo sugiere paquetes).
		if ${BOOTSTRAP_ANDROID10_COMPATIBLE}; then
			PACKAGES+=("proot")
		fi
		PACKAGES+=("coreutils")
		PACKAGES+=("libcurl") # Produces both libcurl and curl subpackage
		PACKAGES+=("dash")
		PACKAGES+=("diffutils")
		PACKAGES+=("findutils")
		PACKAGES+=("gawk")
		PACKAGES+=("grep")
		PACKAGES+=("gzip")
		PACKAGES+=("less")
		PACKAGES+=("procps")
		PACKAGES+=("psmisc")
		PACKAGES+=("sed")
		PACKAGES+=("tar")
		PACKAGES+=("termux-exec")
		# Aurix: sin termux-keyring explícito. Son las claves del repositorio de Termux (inútiles para Aurix) y,
		# como apt ya lo instala como dependencia, compilarlo otra vez falla («File exists»).
		PACKAGES+=("termux-tools")
		PACKAGES+=("util-linux")
		# Aurix: dependencias que algunos programas enlazan sin declararlas (las detecta la comprobación de
		# bibliotecas al crear el zip): libcurl, dpkg-deb y libmagic usan libzstd; lsns, libmount.
		PACKAGES+=("zstd")

		# Additional.
		PACKAGES+=("ed")
		PACKAGES+=("debianutils")
		PACKAGES+=("dos2unix")
		PACKAGES+=("inetutils")
		PACKAGES+=("lsof")
		PACKAGES+=("nano")
		PACKAGES+=("net-tools")
		PACKAGES+=("patch")
		PACKAGES+=("unzip")

		# Handle additional packages.
		for add_pkg in "${ADDITIONAL_PACKAGES[@]}"; do
			if [[ " ${PACKAGES[*]} " != *" $add_pkg "* ]]; then
				PACKAGES+=("$add_pkg")
			fi
		done
		unset add_pkg

		# Build packages.
		for package_name in "${PACKAGES[@]}"; do
			set +e
			build_package "$TERMUX_ARCH" "$package_name" || return $?
			set -e
		done

		# Aurix: decidir qué entra en el zip. Los subpaquetes que se piden a propósito se añaden a mano:
		# libbz2 produce también bzip2 y libcurl también curl, pero no dependen de ellos.
		load_deb_dependencies "$TERMUX_ARCH"
		resolve_wanted_packages "${PACKAGES[@]}" bzip2 curl libmount || return $?
		echo "[*] Paquetes que entran en el sistema base (${#WANTED_PACKAGES[@]}): ${!WANTED_PACKAGES[*]}"

		# Extract the wanted debs.
		extract_debs "$TERMUX_ARCH" || return $?

		# Add termux bootstrap second stage files
		add_termux_bootstrap_second_stage_files "$TERMUX_ARCH"

		# Create bootstrap archive.
		create_bootstrap_archive "$TERMUX_ARCH" || return $?

	done

}

main "$@"
