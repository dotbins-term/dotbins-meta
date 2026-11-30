FROM archlinux:base-devel
RUN pacman -Syu --noconfirm --needed \
      git go rust \
      ncurses libjpeg-turbo libpng libtiff zlib freetype2 fontconfig \
    && pacman -Scc --noconfirm
