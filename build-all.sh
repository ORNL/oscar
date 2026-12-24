#!/usr/bin/env bash
set -Eeuo pipefail

script_path=${BASH_SOURCE[0]}
case $script_path in */*) script_parent=${script_path%/*} ;; *) script_parent=. ;; esac
repository_root=$(CDPATH= cd -- "$script_parent" && pwd)
cd "$repository_root"

command -v node >/dev/null 2>&1 || { printf 'ERROR: Node.js is required to build OSCAR.\n' >&2; exit 1; }
command -v npm >/dev/null 2>&1 || { printf 'ERROR: npm is required to build OSCAR.\n' >&2; exit 1; }

node tools/validate-release-metadata.js
node tools/validate-architecture-invariants.js
node --test tools/update-version.test.js tools/collect-release-contributors.test.js tools/build-all-parity.test.js

build_or_verify_oscar_ctl() {
    local host_os host_arch ctl_dir host_bin go_bin spec target_os target_arch suffix out_path
    case "$(uname -s)" in
        Linux) host_os="linux" ;;
        Darwin) host_os="darwin" ;;
        *) printf 'ERROR: Unsupported Unix host OS for oscar-ctl: %s\n' "$(uname -s)" >&2; exit 1 ;;
    esac
    case "$(uname -m)" in
        x86_64|amd64) host_arch="amd64" ;;
        aarch64|arm64) host_arch="arm64" ;;
        *) printf 'ERROR: Unsupported host architecture for oscar-ctl: %s\n' "$(uname -m)" >&2; exit 1 ;;
    esac

    ctl_dir="$repository_root/build/oscar-ctl/bin"
    host_bin="$ctl_dir/oscar-ctl-${host_os}-${host_arch}"

    if [[ ${OSCAR_CTL_PREBUILT:-0} == 1 ]]; then
        [[ -x $host_bin ]] || {
            printf 'ERROR: OSCAR_CTL_PREBUILT=1 set, but %s is missing or not executable.\n' "$host_bin" >&2
            exit 1
        }
    else
        go_bin=""
        if command -v go >/dev/null 2>&1; then
            go_bin="$(command -v go)"
        elif [[ -x "$HOME/.local/go/bin/go" ]]; then
            go_bin="$HOME/.local/go/bin/go"
        elif [[ -x "/usr/local/go/bin/go" ]]; then
            go_bin="/usr/local/go/bin/go"
        else
            printf 'ERROR: Go 1.26+ is required to compile oscar-ctl (or set OSCAR_CTL_PREBUILT=1 with prebuilt binaries in build/oscar-ctl/bin).\n' >&2
            exit 1
        fi

        mkdir -p "$ctl_dir"
        for spec in linux/amd64 linux/arm64 darwin/arm64 darwin/amd64 windows/amd64; do
            target_os="${spec%/*}"
            target_arch="${spec#*/}"
            suffix=""
            [[ $target_os == windows ]] && suffix=".exe"
            out_path="$ctl_dir/oscar-ctl-${target_os}-${target_arch}${suffix}"
            (
                cd "$repository_root/oscar-ctl"
                CGO_ENABLED=0 GOOS="$target_os" GOARCH="$target_arch" \
                    "$go_bin" build -trimpath -ldflags="-s -w" -o "$out_path" ./cmd/oscar-ctl
            )
            if [[ $target_os != windows ]]; then
                chmod 0755 "$out_path"
            fi
        done
    fi

    if [[ -z ${OSCAR_CTL_BIN:-} ]]; then
        export OSCAR_CTL_BIN="$host_bin"
    fi
}

build_or_verify_oscar_ctl

(
    cd web/oscar-viewer
    npm ci --include=dev --ignore-scripts
    npm run audit:dependencies
    npm run lint
    npx cypress install
    npm run test:component
    npm run build
)

./gradlew --no-parallel \
    :sensorhub-datastore-postgis:test \
    --tests org.sensorhub.impl.datastore.postgis.TestTieredArchiveConfiguration \
    --tests org.sensorhub.impl.datastore.postgis.TestParquetArchiveReader \
    --tests org.sensorhub.impl.datastore.postgis.archive.TestDuckDbResourcePolicy \
    --tests org.sensorhub.impl.datastore.postgis.archive.TestArchiveLifecycleInvariants \
    --tests org.sensorhub.impl.datastore.postgis.database.TestOscarTieredModuleProvider \
    --tests org.sensorhub.impl.datastore.postgis.TestParameterizedQueryBuilder \
    --tests org.sensorhub.impl.datastore.postgis.store.obs.TestObservationKeysetIterator \
    --tests org.sensorhub.impl.datastore.postgis.store.obs.TestLazyTieredStreamLifecycle \
    --tests org.sensorhub.impl.datastore.postgis.connection.TestCancellableConnectionScope \
    --tests org.sensorhub.impl.datastore.postgis.archive.TestCqlMutatedGenerationCountCache

./gradlew --no-parallel \
    :osh-core:sensorhub-service-consys:test \
    --tests org.sensorhub.impl.service.consys.TestRestApiServletClientDisconnect \
    :sensorhub-service-mqtt-hivemq:test \
    --tests org.sensorhub.impl.service.hivemq.TestWebSocketProxyDisconnect \
    :sensorhub-service-oscar:test \
    :sensorhub-security-basic-session:test \
    :sensorhub-service-bucket:test \
    :sensorhub-service-dailyfile-journal:test \
    :sensorhub-process-ocr:test \
    :sensorhub-system-lane:test

./gradlew --no-parallel \
    :sensorhub-utils-rad:test \
    --tests org.sensorhub.impl.utils.rad.cambio.CambioTempDirectoryTest \
    --tests org.sensorhub.impl.utils.rad.dailyfile.DailyFileAppenderTest \
    --tests org.sensorhub.impl.utils.rad.eml.EmlArchiveAndRuntimeTest \
    --tests org.sensorhub.impl.utils.rad.webid.SpectroscopyAndTrustRegistryTest \
    --tests org.sensorhub.impl.utils.rad.output.OccupancyOutputConcurrencyTest

./gradlew --no-parallel \
    :sensorhub-driver-aspect:test \
    --tests com.botts.impl.sensor.aspect.MessageHandlerJournalTest \
    :sensorhub-driver-ffmpeg:test \
    --tests org.sensorhub.impl.sensor.ffmpeg.controls.FileControlPublicationTest \
    --tests org.sensorhub.impl.sensor.ffmpeg.controls.HLSControlHandlerRegistryTest \
    --tests org.sensorhub.impl.sensor.ffmpeg.MediaMtxSidecarManagerTest \
    --tests org.sensorhub.impl.sensor.ffmpeg.FFMPEGSensorReconnectTest \
    --tests org.sensorhub.impl.sensor.ffmpeg.controls.hls.HlsStreamHandlerTest \
    --tests org.sensorhub.impl.sensor.ffmpeg.outputs.FileOutputHlsOptionsTest \
    --tests org.sensorhub.impl.sensor.ffmpeg.outputs.FileOutputTimestampNormalizerTest \
    --tests org.sensorhub.mpegts.MpegTsProcessorTranscodeTimingTest \
    :sensorhub-driver-rapiscan:test \
    --tests com.botts.impl.sensor.rapiscan.MessageHandlerJournalTest \
    --tests com.botts.impl.sensor.rapiscan.MessageHandlerTest \
    :sensorhub-driver-rs350:test \
    --tests com.botts.impl.sensor.rs350.MessageHandlerJournalTest

tools/test-storage-scripts.sh
tools/test-archive-object-helper.sh
tools/test-wal-archive.sh
tools/test-wal-restore-merge.sh

./gradlew build -x test -x osgi

compgen -G 'build/distributions/oscar-*.zip' >/dev/null || {
    printf 'ERROR: The OSCAR connected release ZIP was not produced.\n' >&2
    exit 1
}

printf 'OSCAR connected release created in build/distributions.\n'
