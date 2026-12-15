#!/bin/bash

# Script de build da PJSIP para Android - todas as ABIs usadas pelos apps
# Gera, para cada ABI, a libpjsua2.so (SWIG/JNI, mesmo formato da lib usada no
# AiresReporter) e o pj/compat/os_auto_android.h, que é o os_auto.h gerado pelo
# configure-android. A pasta de headers do Libs é compartilhada entre
# plataformas: o pj/compat/os_auto.h dela escolhe os_auto_android.h ou
# os_auto_ios.h conforme a plataforma.
#
# Uso: ANDROID_NDK_ROOT=/caminho/para/ndk ./build-pjsip-android.sh [caminho/para/pjsip]
#
# Requisitos: Linux, macOS ou WSL; Android NDK; make; swig; javac (JDK).
#
# Variáveis opcionais:
#   APP_PLATFORM      Nível mínimo de API (padrão: android-26)
#   ANDROID_ABIS      ABIs a compilar (padrão: "arm64-v8a armeabi-v7a x86_64")
#   LIBS_DIR          Repositório Libs (padrão: <pai do pjsip>/Libs)
#   OPENSSL_ROOT      OpenSSL instalado por ABI: <raiz>/<abi>/include e <raiz>/<abi>/lib
#                     (saída do "make install_dev" de cada ABI). Quando definido,
#                     substitui OPENSSL_INCLUDE e OPENSSL_LIB_ROOT.
#   OPENSSL_INCLUDE   Pasta que contém openssl/ssl.h
#                     (padrão: $LIBS_DIR/extra/openssl/4.0.2/include)
#   OPENSSL_LIB_ROOT  Pasta com <abi>/libssl.so e <abi>/libcrypto.so
#                     (padrão: $LIBS_DIR/lib/android)
#   OPUS_INCLUDE      Pasta que contém opus/opus.h (padrão: $LIBS_DIR/include)
#   OPUS_LIB_ROOT     Pasta com <abi>/libopus.a (padrão: $LIBS_DIR/lib/android)
#   ANDROID_CFLAGS_EXTRA
#                     CFLAGS adicionais do build. O padrão desliga o FFmpeg: o
#                     config_site.h define PJMEDIA_HAS_FFMPEG 1 (usado no iOS),
#                     mas no Android o vídeo usa o MediaCodec e não há FFmpeg.
#                     Essas macros só escolhem codecs/conversores compilados e
#                     não alteram structs públicas.
#   INSTALL=1         Copia o resultado para o Libs:
#                       libpjsua2.so       -> $LIBS_DIR/lib/android/<abi>/
#                       os_auto_android.h  -> $LIBS_DIR/extra/pjsip/<versão>/include/pj/compat/

clear

set -e  # Sai do script se qualquer comando falhar

# Cores para output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

# Configurações
APP_PLATFORM=${APP_PLATFORM:-android-26}
ANDROID_ABIS=(${ANDROID_ABIS:-arm64-v8a armeabi-v7a x86_64})
PJSIP_DIR=$(cd "${1:-$(pwd)}" && pwd)  # Usa o diretório atual se não for especificado
BUILD_DIR="$PJSIP_DIR/build-android"
LOG_FILE="$BUILD_DIR/build.log"
PARENT_DIR="$(cd "$(dirname "$PJSIP_DIR")" && pwd)"
LIBS_DIR=${LIBS_DIR:-$PARENT_DIR/Libs}
OPENSSL_ROOT=${OPENSSL_ROOT:-}
OPENSSL_INCLUDE=${OPENSSL_INCLUDE:-$LIBS_DIR/extra/openssl/4.0.2/include}
OPENSSL_LIB_ROOT=${OPENSSL_LIB_ROOT:-$LIBS_DIR/lib/android}
OPUS_INCLUDE=${OPUS_INCLUDE:-$LIBS_DIR/include}
OPUS_LIB_ROOT=${OPUS_LIB_ROOT:-$LIBS_DIR/lib/android}
ANDROID_CFLAGS_EXTRA=${ANDROID_CFLAGS_EXTRA:--DPJMEDIA_HAS_LIBAVFORMAT=0 -DPJMEDIA_HAS_LIBAVCODEC=0 -DPJMEDIA_HAS_LIBAVUTIL=0 -DPJMEDIA_HAS_LIBSWSCALE=0 -DPJMEDIA_HAS_LIBAVDEVICE=0}
SWIG_JAVA_DIR="$PJSIP_DIR/pjsip-apps/src/swig/java"
GENERATED_OS_AUTO="$PJSIP_DIR/pjlib/include/pj/compat/os_auto.h"

# Função para log
log() {
    echo -e "${GREEN}[$(date '+%Y-%m-%d %H:%M:%S')] $1${NC}"
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $1" >> "$LOG_FILE"
}

error() {
    echo -e "${RED}[ERRO] $1${NC}" >&2
    echo "[ERRO] $1" >> "$LOG_FILE"
    exit 1
}

warning() {
    echo -e "${YELLOW}[AVISO] $1${NC}"
    echo "[AVISO] $1" >> "$LOG_FILE"
}

# Funções para localizar o OpenSSL de uma ABI. O configuration.h do OpenSSL é
# gerado por plataforma (32 ou 64 bits), então com OPENSSL_ROOT cada ABI usa os
# próprios headers.
openssl_include_for() {
    if [ -n "$OPENSSL_ROOT" ]; then
        echo "$OPENSSL_ROOT/$1/include"
    else
        echo "$OPENSSL_INCLUDE"
    fi
}

openssl_lib_dir_for() {
    if [ -n "$OPENSSL_ROOT" ]; then
        echo "$OPENSSL_ROOT/$1/lib"
    else
        echo "$OPENSSL_LIB_ROOT/$1"
    fi
}

# Função para ler a versão da PJSIP (ex.: 2.14.1)
get_pjsip_version() {
    local version_file="$PJSIP_DIR/version.mak"
    local major minor rev
    major=$(sed -n -E 's/^export PJ_VERSION_MAJOR *:= *([0-9]+).*/\1/p' "$version_file")
    minor=$(sed -n -E 's/^export PJ_VERSION_MINOR *:= *([0-9]+).*/\1/p' "$version_file")
    rev=$(sed -n -E 's/^export PJ_VERSION_REV *:= *([0-9]+).*/\1/p' "$version_file")

    if [ -n "$rev" ]; then
        echo "$major.$minor.$rev"
    else
        echo "$major.$minor"
    fi
}

# Função para verificar pré-requisitos
check_prerequisites() {
    log "Verificando pré-requisitos..."

    # Verifica se está no diretório da PJSIP
    if [ ! -f "$PJSIP_DIR/configure-android" ]; then
        error "configure-android não encontrado em $PJSIP_DIR. Certifique-se de estar no diretório da PJSIP ou forneça o caminho correto."
    fi

    # O config_site.h define vídeo, limites de chamadas, SDP etc. e altera o
    # layout das structs: precisa ser o mesmo usado no app.
    if [ ! -f "$PJSIP_DIR/pjlib/include/pj/config_site.h" ]; then
        error "pjlib/include/pj/config_site.h não encontrado."
    fi

    # Verifica o NDK
    if [ -z "$ANDROID_NDK_ROOT" ] || [ ! -d "$ANDROID_NDK_ROOT" ]; then
        error "ANDROID_NDK_ROOT não definido ou inválido. Ex.: ANDROID_NDK_ROOT=\$HOME/Android/Sdk/ndk/28.1.13356709"
    fi

    # Verifica ferramentas necessárias
    for tool in make swig javac; do
        if ! command -v $tool &> /dev/null; then
            error "$tool não encontrado. Instale-o antes de continuar."
        fi
    done

    if [ ! -f "$OPUS_INCLUDE/opus/opus.h" ]; then
        error "opus/opus.h não encontrado em $OPUS_INCLUDE. Defina OPUS_INCLUDE."
    fi

    # Verifica dependências de cada ABI
    for abi in "${ANDROID_ABIS[@]}"; do
        local ssl_include
        local ssl_lib_dir
        ssl_include=$(openssl_include_for "$abi")
        ssl_lib_dir=$(openssl_lib_dir_for "$abi")

        if [ ! -f "$ssl_include/openssl/ssl.h" ]; then
            error "openssl/ssl.h não encontrado em $ssl_include. Use os headers do mesmo OpenSSL das libssl.so/libcrypto.so de Android (OPENSSL_ROOT ou OPENSSL_INCLUDE)."
        fi

        for lib in "$ssl_lib_dir/libssl.so" "$ssl_lib_dir/libcrypto.so" "$OPUS_LIB_ROOT/$abi/libopus.a"; do
            if [ ! -f "$lib" ]; then
                error "Biblioteca não encontrada para $abi: $lib"
            fi
        done
    done

    log "Pré-requisitos OK"
}

# Função para montar as pastas --with-ssl e --with-opus de uma ABI.
# O configure espera <dir>/include e <dir>/lib, mas no Libs os headers e as
# bibliotecas de cada ABI ficam em pastas separadas.
prepare_dependencies() {
    local abi=$1
    local deps_path="$BUILD_DIR/deps/$abi"

    rm -rf "$deps_path"
    mkdir -p "$deps_path/ssl/include" "$deps_path/ssl/lib" \
             "$deps_path/opus/include" "$deps_path/opus/lib"

    local ssl_include
    local ssl_lib_dir
    ssl_include=$(openssl_include_for "$abi")
    ssl_lib_dir=$(openssl_lib_dir_for "$abi")

    cp -R "$ssl_include/openssl" "$deps_path/ssl/include/"
    cp "$ssl_lib_dir/libssl.so" "$ssl_lib_dir/libcrypto.so" "$deps_path/ssl/lib/"

    cp -R "$OPUS_INCLUDE/opus" "$deps_path/opus/include/"
    cp "$OPUS_LIB_ROOT/$abi/libopus.a" "$deps_path/opus/lib/"
}

# Função para conferir se o configure gerou os headers para Android
check_generated_headers() {
    local abi=$1
    local os_auto="$GENERATED_OS_AUTO"

    grep -q "^#define PJ_ANDROID 1" "$os_auto" || \
        error "os_auto.h gerado para $abi não define PJ_ANDROID. Verifique o configure-android no log."

    if grep -q "^#define PJ_DARWINOS 1" "$os_auto"; then
        error "os_auto.h gerado para $abi define PJ_DARWINOS."
    fi

    grep -q "^#define PJ_HAS_SSL_SOCK 1" "$os_auto" || \
        error "OpenSSL não detectado pelo configure para $abi (PJ_HAS_SSL_SOCK ausente em os_auto.h). Verifique o log."

    grep -q -- "-lopus" "$PJSIP_DIR/build.mak" || \
        warning "Opus não detectado pelo configure para $abi (-lopus ausente em build.mak)."
}

# Função para conferir se o config_site.h usado no build é o mesmo dos headers
# do Libs. Ele altera o layout das structs (vídeo, limites de chamadas, SDP etc.),
# então a lib e os headers usados pelos apps precisam ter o mesmo.
check_config_site() {
    local version=$1
    local libs_config_site="$LIBS_DIR/extra/pjsip/$version/include/pj/config_site.h"

    if [ ! -f "$libs_config_site" ]; then
        warning "config_site.h não encontrado em $libs_config_site; comparação ignorada."
        return
    fi

    # Linhas #undef só evitam avisos de redefinição e não mudam os valores
    if ! diff -q -w -I "^#undef" "$PJSIP_DIR/pjlib/include/pj/config_site.h" "$libs_config_site" &> /dev/null; then
        diff -w "$PJSIP_DIR/pjlib/include/pj/config_site.h" "$libs_config_site" >> "$LOG_FILE" || true
        error "config_site.h do pjproject difere de $libs_config_site. Alinhe os dois antes do build (diferenças no log)."
    fi

    log "config_site.h igual ao do Libs"
}

# Função para build para uma ABI específica
build_abi() {
    local abi=$1
    local build_path="$BUILD_DIR/$abi"

    log "Construindo para $abi ($APP_PLATFORM)..."

    mkdir -p "$build_path"
    prepare_dependencies "$abi"
    cd "$PJSIP_DIR"

    # Limpa builds anteriores (mas não falha se não conseguir)
    make distclean &> /dev/null || true
    make -C "$SWIG_JAVA_DIR" clean &> /dev/null || true

    # Executa configure-android
    log "Executando configure-android para $abi..."
    log "--with-ssl=$BUILD_DIR/deps/$abi/ssl"
    log "--with-opus=$BUILD_DIR/deps/$abi/opus"
    log "CFLAGS adicionais: $ANDROID_CFLAGS_EXTRA"
    CFLAGS="$ANDROID_CFLAGS_EXTRA" CXXFLAGS="$ANDROID_CFLAGS_EXTRA" \
    TARGET_ABI=$abi APP_PLATFORM=$APP_PLATFORM ./configure-android --use-ndk-cflags \
        --with-ssl="$BUILD_DIR/deps/$abi/ssl" \
        --with-opus="$BUILD_DIR/deps/$abi/opus" >> "$LOG_FILE" 2>&1 || error "Falha no configure-android para $abi"

    check_generated_headers "$abi"

    # Build das bibliotecas estáticas
    log "Compilando para $abi (isso pode levar alguns minutos)..."
    make dep >> "$LOG_FILE" 2>&1 || error "Falha no make dep para $abi"
    make clean >> "$LOG_FILE" 2>&1
    make >> "$LOG_FILE" 2>&1 || error "Falha no make para $abi"

    # Build da libpjsua2.so (SWIG/JNI)
    log "Gerando libpjsua2.so para $abi..."
    make -C "$PJSIP_DIR/pjsip-apps/src/swig" java >> "$LOG_FILE" 2>&1 || error "Falha no build do SWIG Java para $abi"

    local so_file="$SWIG_JAVA_DIR/android/pjsua2/src/main/jniLibs/$abi/libpjsua2.so"
    if [ ! -f "$so_file" ]; then
        error "libpjsua2.so não encontrada em $so_file"
    fi

    # Coleta o resultado da ABI
    log "Coletando resultado para $abi..."
    rm -rf "$build_path"
    mkdir -p "$build_path/lib"
    cp "$so_file" "$build_path/lib/"
    cp "$GENERATED_OS_AUTO" "$build_path/os_auto.h"

    log "Build concluído para $abi"
}

# Macro do compilador que identifica a arquitetura de cada ABI
abi_arch_macro() {
    case $1 in
        arm64-v8a)   echo "__aarch64__" ;;
        armeabi-v7a) echo "__arm__" ;;
        x86_64)      echo "__x86_64__" ;;
        x86)         echo "__i386__" ;;
        *)           error "ABI sem macro de arquitetura conhecida: $1" ;;
    esac
}

# Função para gerar o os_auto_android.h a partir do os_auto.h gerado.
# Um único arquivo atende todas as ABIs. Os os_auto.h gerados só podem diferir
# em PJ_OS_NAME (só texto) e em PJ_POOL_ALIGNMENT (8 em 64 bits, 4 em 32 bits),
# que passa a ser escolhido pela arquitetura. Qualquer outra diferença mudaria
# o layout das structs entre as ABIs e interrompe o build.
create_os_auto_android() {
    local version=$1
    local reference_abi="${ANDROID_ABIS[0]}"
    local reference="$BUILD_DIR/$reference_abi/os_auto.h"
    local output="$BUILD_DIR/os_auto_android.h"
    local alignment_block

    log "Conferindo os_auto.h gerado entre as ABIs..."

    for abi in "${ANDROID_ABIS[@]:1}"; do
        local differences
        differences=$(diff -I '^#define PJ_OS_NAME' -I '^#define PJ_POOL_ALIGNMENT' \
                      "$reference" "$BUILD_DIR/$abi/os_auto.h" || true)

        if [ -n "$differences" ]; then
            echo "$differences" >> "$LOG_FILE"
            error "os_auto.h de $abi difere de $reference_abi além de PJ_OS_NAME/PJ_POOL_ALIGNMENT. Veja o log."
        fi
    done

    # Bloco com o PJ_POOL_ALIGNMENT gerado para cada ABI
    alignment_block="/* PJ_POOL_ALIGNMENT gerado pelo configure de cada ABI */"
    local keyword="#if"
    for abi in "${ANDROID_ABIS[@]}"; do
        local value
        value=$(sed -n -E 's/^#define PJ_POOL_ALIGNMENT +([0-9]+).*/\1/p' "$BUILD_DIR/$abi/os_auto.h")
        [ -n "$value" ] || error "PJ_POOL_ALIGNMENT não encontrado no os_auto.h de $abi."
        alignment_block+=$'\n'"$keyword defined($(abi_arch_macro "$abi"))"$'\n'"#   define PJ_POOL_ALIGNMENT $value"
        keyword="#elif"
    done
    alignment_block+=$'\n'"#else"$'\n'"#   error \"os_auto_android.h: arquitetura sem PJ_POOL_ALIGNMENT\""$'\n'"#endif"

    # Troca o include guard para não colidir com o do seletor pj/compat/os_auto.h
    {
        echo "/* pj/compat/os_auto.h gerado pelo configure-android (pjsip $version, $APP_PLATFORM,"
        echo " * ABIs: ${ANDROID_ABIS[*]}) pelo build-pjsip-android.sh."
        echo " * Incluído por pj/compat/os_auto.h quando __ANDROID__ está definido. */"
        while IFS= read -r line; do
            case $line in
                *"Generated from os_auto.h.in by configure"*) ;;
                "#define PJ_OS_NAME "*) echo '#define PJ_OS_NAME "linux-android"' ;;
                "#define PJ_POOL_ALIGNMENT "*) echo "$alignment_block" ;;
                *) echo "${line//__PJ_COMPAT_OS_AUTO_H__/__PJ_COMPAT_OS_AUTO_ANDROID_H__}" ;;
            esac
        done < "$reference"
    } > "$output"

    log "os_auto_android.h em: $output"
}

# Função para copiar o resultado para o Libs
install_to_libs() {
    local version=$1
    local compat_dir="$LIBS_DIR/extra/pjsip/$version/include/pj/compat"

    log "Instalando no Libs ($LIBS_DIR)..."

    for abi in "${ANDROID_ABIS[@]}"; do
        mkdir -p "$LIBS_DIR/lib/android/$abi"
        cp "$BUILD_DIR/$abi/lib/libpjsua2.so" "$LIBS_DIR/lib/android/$abi/"
        log "  libpjsua2.so -> $LIBS_DIR/lib/android/$abi/"
    done

    if [ ! -f "$compat_dir/os_auto.h" ] || ! grep -q "os_auto_android.h" "$compat_dir/os_auto.h"; then
        error "$compat_dir/os_auto.h não é o seletor por plataforma (não inclui os_auto_android.h)."
    fi

    cp "$BUILD_DIR/os_auto_android.h" "$compat_dir/"
    log "  os_auto_android.h -> $compat_dir/"
}

# Função para criar um arquivo de informação
create_info_file() {
    local version=$1

    cat > "$BUILD_DIR/INFO.txt" << EOF
PJSIP Android Build Information
===============================
Data do build: $(date)
Versão da PJSIP: $version
Nível mínimo de API: $APP_PLATFORM
ABIs: ${ANDROID_ABIS[*]}
NDK: $ANDROID_NDK_ROOT
Diretório PJSIP: $PJSIP_DIR
OpenSSL (headers): $(openssl_include_for "<abi>")
OpenSSL (libs): $(openssl_lib_dir_for "<abi>")
Opus (headers): $OPUS_INCLUDE
Opus (libs): $OPUS_LIB_ROOT/<abi>

Arquivos gerados:
- libpjsua2.so por ABI: {abi}/lib/
- os_auto.h gerado por ABI: {abi}/os_auto.h
- os_auto.h para o Libs: os_auto_android.h
- Log: build.log

Para usar no Projucer (exportador Android):
1. Header Search Paths: .../Libs/extra/pjsip/$version/include
   (o pj/compat/os_auto.h dessa pasta inclui os_auto_android.h no Android)
2. Extra Library Search Paths: .../Libs/lib/android/\${ANDROID_ABI}
3. External Libraries to Link: libpjsua2.so
4. Preprocessor Definitions: PJ_AUTOCONF=1

EOF
    log "Arquivo INFO.txt criado"
}

# Função principal
main() {
    # Cria diretórios necessários ANTES de qualquer log
    mkdir -p "$BUILD_DIR"

    # Agora podemos usar o LOG_FILE
    echo "=== Início do build: $(date) ===" > "$LOG_FILE"

    log "=== Iniciando build da PJSIP para Android ==="
    log "Diretório PJSIP: $PJSIP_DIR"
    log "Diretório de build: $BUILD_DIR"

    # Verifica pré-requisitos
    check_prerequisites

    local version
    version=$(get_pjsip_version)
    log "Versão da PJSIP: $version"

    check_config_site "$version"

    # Build para cada ABI
    for abi in "${ANDROID_ABIS[@]}"; do
        log "=== Build para $abi ==="
        build_abi "$abi"
    done

    # Gera o os_auto_android.h
    log "=== Gerando os_auto_android.h ==="
    create_os_auto_android "$version"

    # Cria arquivo de informação
    create_info_file "$version"

    if [ "$INSTALL" == "1" ]; then
        log "=== Instalando no Libs ==="
        install_to_libs "$version"
    else
        log "Para copiar o resultado para o Libs, execute novamente com INSTALL=1"
    fi

    log "=== Build concluído com sucesso! ==="
    log "Log completo em: $LOG_FILE"
    log "Informações adicionais em: $BUILD_DIR/INFO.txt"

    # Mostra informações resumidas
    echo -e "\n${GREEN}Resumo do build:${NC}"
    for abi in "${ANDROID_ABIS[@]}"; do
        echo "  $abi: $(du -h "$BUILD_DIR/$abi/lib/libpjsua2.so" | cut -f1) libpjsua2.so"
    done
}

# Executa a função principal
main
