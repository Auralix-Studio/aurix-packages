TERMUX_PKG_HOMEPAGE=https://github.com/fastfetch-cli/fastfetch
TERMUX_PKG_DESCRIPTION="A maintained, feature-rich and performance oriented, neofetch like system information tool"
TERMUX_PKG_LICENSE="MIT"
TERMUX_PKG_MAINTAINER="@termux"
TERMUX_PKG_VERSION="2.73.1"
TERMUX_PKG_SRCURL=https://github.com/fastfetch-cli/fastfetch/archive/refs/tags/${TERMUX_PKG_VERSION}.tar.gz
TERMUX_PKG_SHA256=56c00419319b5d5ea33c927da7977c08fcbf52e4a330d83cbd146d653482d71e
# Aurix: es una terminal de teléfono sin escritorio. Sin X11, Wayland, GPU, sonido ni ImageMagick: esas dependencias
# de compilación obligaban a construir mesa y LLVM.
TERMUX_PKG_BUILD_DEPENDS="libandroid-wordexp-static, zlib"
TERMUX_PKG_AUTO_UPDATE=true
TERMUX_PKG_EXTRA_CONFIGURE_ARGS="
-DTARGET_DIR_HOME=${TERMUX_ANDROID_HOME}
-DTARGET_DIR_ROOT=${TERMUX_PREFIX}
-DTARGET_DIR_USR=${TERMUX_PREFIX}
-DENABLE_VULKAN=OFF -DENABLE_OPENCL=OFF -DENABLE_EGL=OFF -DENABLE_GLX=OFF -DENABLE_DRM=OFF
-DENABLE_WAYLAND=OFF -DENABLE_XCB_RANDR=OFF -DENABLE_XRANDR=OFF -DENABLE_PULSE=OFF
-DENABLE_DBUS=OFF -DENABLE_DCONF=OFF -DENABLE_GIO=OFF -DENABLE_SQLITE3=OFF -DENABLE_FREETYPE=OFF -DENABLE_ELF=OFF
-DENABLE_IMAGEMAGICK7=OFF -DENABLE_IMAGEMAGICK6=OFF -DENABLE_CHAFA=OFF
"

termux_step_pre_configure() {
	# All referenced AImageDecoder_* / AndroidBitmap_compress symbols in libjnigraphics.so
	# are API 30+ weak symbols when targeting API < 30, so -Wl,--as-needed drops
	# libjnigraphics.so from DT_NEEDED and calls jump to NULL on API >= 30.
	LDFLAGS+=" -Wl,--no-as-needed,-ljnigraphics,--as-needed"
}
