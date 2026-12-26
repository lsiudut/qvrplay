FROM docker.io/library/archlinux:base
RUN pacman -Syu --noconfirm --needed base-devel mingw-w64-gcc qt6-base rustup \
        python python-pefile curl 7zip nasm && pacman -Scc --noconfirm
RUN rustup default 1.98.1 && rustup target add x86_64-pc-windows-gnu
WORKDIR /source
