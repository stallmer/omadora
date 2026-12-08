#!/usr/bin/env bash

set -euo pipefail

###############################################################################
# 12" MacBook audio driver (Cirrus Logic CS4208)
###############################################################################
# The stock snd-hda-codec-cs420x module does not drive the speakers and
# microphone of the 12" MacBook (MacBook9,1 and MacBook10,1). This phase builds
# the patched module from github.com/juicecultus/macbook12-audio-driver against
# the image's own kernel and installs it under /usr/lib/modules/<kernel>/updates,
# which depmod ranks ahead of the stock copy.
#
# The module only binds to a Cirrus CS4208 codec. Machines with another codec
# (the Framework 13 uses Realtek) never load it and keep the stock driver.
#
# The driver is pinned by commit and sha256, so a changed or tampered download
# fails the build. Renovate does not manage this pin; bump COMMIT and SHA256
# together (SHA256 is of the GitHub archive tarball for that commit).
#
# 35-macbook-audio-resume.patch is applied to the driver source before the build:
# upstream configures the codec only at probe and has no resume callback, so
# audio stayed off after system sleep until a reboot. The patch says why in its
# header. A COMMIT bump must keep it applying, or the build fails here.
#
# The upstream install script is used only with -k, which prepares the source
# tree: it downloads the matching kernel.org source and patches it. Its default
# mode and its DKMS mode write into /lib/modules at run time, which is read-only
# on a bootc system, so the build and install steps are done here instead.
#
# The build needs the kernel headers for the kernel in this image (not the
# build container's own kernel), so the script reads the version from
# /usr/lib/modules. The build tools are removed again afterwards unless the
# image already had them.
###############################################################################

COMMIT="75884e2b685c8c4ca249f66e23b921d8f69a98f9"
SHA256="441fb51589b365d9d75ce18851e6beb53443df678d1d4fbdc072d99fd56d4e57"
URL="https://github.com/juicecultus/macbook12-audio-driver/archive/${COMMIT}.tar.gz"
MODULE="snd-hda-codec-cs420x"
PATCH_FILE="$(dirname "$(realpath "$0")")/35-macbook-audio-resume.patch"

echo "::group:: Build MacBook 12 audio driver"

# The image carries exactly one kernel. More or fewer means the base changed
# and this phase needs a look, so fail loudly instead of guessing.
mapfile -t kernels < <(find /usr/lib/modules -mindepth 1 -maxdepth 1 -type d -printf '%f\n')
if [[ "${#kernels[@]}" -ne 1 ]]; then
	echo "::error::expected one kernel in /usr/lib/modules, found: ${kernels[*]:-none}" >&2
	exit 1
fi
kver="${kernels[0]}"

tmp="$(mktemp -d)"
installed_here=()
cleanup() {
	rm -rf "${tmp}"
	if [[ "${#installed_here[@]}" -gt 0 ]]; then
		dnf5 remove -y "${installed_here[@]}" || true
	fi
}
trap cleanup EXIT

# Install only the build tools the image lacks, and remember which, so the
# cleanup removes exactly those.
tools=()
for pkg in gcc make patch wget; do
	rpm -q "${pkg}" >/dev/null 2>&1 || tools+=("${pkg}")
done
if [[ "${#tools[@]}" -gt 0 ]]; then
	dnf5 install -y "${tools[@]}"
	installed_here+=("${tools[@]}")
fi

# kernel-devel must match the image's kernel exactly, but Fedora's mirrors keep
# only the newest kernel. When base-main ships an older one, dnf cannot find it
# (December 6, 2026: the image had 7.3.6 after Fedora had moved to 7.3.7, and
# every build failed here). Koji keeps every build, so fall back to its signed
# copy, and install it only if its signature checks out against the image's
# own Fedora key. Koji's top-level RPMs are unsigned; the signed copies are
# under data/signed/<key id>/.
install_kernel_devel_from_koji() {
	local version="${kver%%-*}" rest="${kver#*-}"
	local arch="${rest##*.}" release="${rest%.*}"
	local base="https://kojipkgs.fedoraproject.org/packages/kernel/${version}/${release}/data/signed"
	local name key="" dir rpmfile="${tmp}/${kdevel}.rpm" keyid check
	name="RPM-GPG-KEY-fedora-$(rpm -E %fedora)-primary"

	# fedora-gpg-keys ships the keys in /usr/share/pki/rpm-gpg; older
	# releases had them in /etc/pki/rpm-gpg.
	for dir in /usr/share/pki/rpm-gpg /etc/pki/rpm-gpg; do
		if [[ -f "${dir}/${name}" ]]; then
			key="${dir}/${name}"
			break
		fi
	done
	if [[ -z "${key}" ]]; then
		echo "::error::Fedora signing key ${name} is missing" >&2
		exit 1
	fi
	# Importing a key that is already there is harmless; the signature check
	# below is the gate either way.
	rpmkeys --import "${key}" || true

	for keyid in $(curl --fail --retry 3 --silent --show-error --location "${base}/" |
		grep -oE 'href="[0-9a-f]{8}/"' | grep -oE '[0-9a-f]{8}'); do
		curl --fail --retry 3 --silent --show-error --location \
			--output "${rpmfile}" "${base}/${keyid}/${arch}/${kdevel}.rpm" || continue
		check="$(rpmkeys --checksig "${rpmfile}" 2>&1 || true)"
		if [[ "${check}" == *"signatures OK"* ]]; then
			echo "Installing ${kdevel} from Koji (signed copy ${keyid}): ${check}"
			dnf5 install -y "${rpmfile}"
			return 0
		fi
		echo "Rejected Koji copy ${keyid}: ${check}" >&2
	done
	echo "::error::no Fedora-signed ${kdevel} found on Koji" >&2
	exit 1
}

kdevel="kernel-devel-${kver}"
if ! rpm -q "${kdevel}" >/dev/null 2>&1; then
	if ! dnf5 install -y "${kdevel}"; then
		echo "${kdevel} is not on the Fedora mirrors; trying Koji"
		install_kernel_devel_from_koji
	fi
	installed_here+=("${kdevel}")
fi

curl --fail --retry 3 --silent --show-error --location \
	--output "${tmp}/driver.tar.gz" "${URL}"
echo "${SHA256}  ${tmp}/driver.tar.gz" | sha256sum --check --strict

src="${tmp}/driver"
mkdir "${src}"
tar -xzf "${tmp}/driver.tar.gz" -C "${src}" --strip-components=1

# Restore audio after system sleep (see the header). The upstream script copies
# these sources into the kernel tree, so patch them before it runs.
patch -d "${src}" -p1 --forward --no-backup-if-mismatch < "${PATCH_FILE}"

# Prepare the source tree for this kernel (downloads and patches kernel.org's
# sound/hda source), then build only the module. Run inside the tree because
# the upstream script uses relative paths.
(
	cd "${src}"
	bash install.cirrus.driver.sh -k "${kver}"
	make -f Makefile_cs420x KERNELRELEASE="${kver}"
)

ko="${src}/build/hda/codecs/cirrus/${MODULE}.ko"
if [[ ! -f "${ko}" ]]; then
	echo "::error::${MODULE}.ko was not built" >&2
	exit 1
fi

# The module must be built for this kernel, or it will refuse to load.
if [[ "$(modinfo -F vermagic "${ko}" | awk '{print $1}')" != "${kver}" ]]; then
	echo "::error::${MODULE}.ko vermagic does not match kernel ${kver}" >&2
	exit 1
fi

install -D -m0644 "${ko}" "/usr/lib/modules/${kver}/updates/${MODULE}.ko"
depmod -a "${kver}"

# Prove depmod now resolves the module name to our copy, not the stock one.
resolved="$(realpath "$(modinfo -k "${kver}" -n snd_hda_codec_cs420x)")"
if [[ "${resolved}" != "/usr/lib/modules/${kver}/updates/${MODULE}.ko" ]]; then
	echo "::error::depmod resolves snd_hda_codec_cs420x to ${resolved}, not the patched module" >&2
	exit 1
fi

echo "::endgroup::"
