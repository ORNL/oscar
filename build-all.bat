@echo off
setlocal
cd /d "%~dp0" || exit /b 1

where node.exe >nul 2>&1 || (
    echo ERROR: Node.js is required to build OSCAR. 1>&2
    exit /b 1
)
where npm.cmd >nul 2>&1 || (
    echo ERROR: npm is required to build OSCAR. 1>&2
    exit /b 1
)

node tools\validate-release-metadata.js || exit /b 1
node tools\validate-architecture-invariants.js || exit /b 1
node --test tools\update-version.test.js tools\collect-release-contributors.test.js tools\build-all-parity.test.js || exit /b 1

if "%OSCAR_CTL_PREBUILT%"=="1" (
    if not exist "build\oscar-ctl\bin\oscar-ctl-windows-amd64.exe" (
        echo ERROR: OSCAR_CTL_PREBUILT=1 set, but build\oscar-ctl\bin\oscar-ctl-windows-amd64.exe is missing. 1>&2
        exit /b 1
    )
) else (
    where go.exe >nul 2>&1 || (
        echo ERROR: Go 1.26+ is required to compile oscar-ctl ^(or set OSCAR_CTL_PREBUILT=1 with prebuilt binaries in build\oscar-ctl\bin^). 1>&2
        exit /b 1
    )
    if not exist "build\oscar-ctl\bin" mkdir "build\oscar-ctl\bin" || exit /b 1
    call :build_oscar_ctl_target linux amd64 "" || exit /b 1
    call :build_oscar_ctl_target linux arm64 "" || exit /b 1
    call :build_oscar_ctl_target darwin arm64 "" || exit /b 1
    call :build_oscar_ctl_target darwin amd64 "" || exit /b 1
    call :build_oscar_ctl_target windows amd64 ".exe" || exit /b 1
)

pushd "web\oscar-viewer" || exit /b 1
call npm ci --include=dev --ignore-scripts || goto viewer_build_failed
call npm run audit:dependencies || goto viewer_build_failed
call npm run lint || goto viewer_build_failed
call npx cypress install || goto viewer_build_failed
if not defined CYPRESS_BROWSER set "CYPRESS_BROWSER=electron"
call npm run test:component || goto viewer_build_failed
call npm run build || goto viewer_build_failed
popd

call gradlew.bat --no-parallel :sensorhub-datastore-postgis:test --tests org.sensorhub.impl.datastore.postgis.TestTieredArchiveConfiguration --tests org.sensorhub.impl.datastore.postgis.TestParquetArchiveReader --tests org.sensorhub.impl.datastore.postgis.archive.TestDuckDbResourcePolicy --tests org.sensorhub.impl.datastore.postgis.archive.TestArchiveLifecycleInvariants --tests org.sensorhub.impl.datastore.postgis.database.TestOscarTieredModuleProvider --tests org.sensorhub.impl.datastore.postgis.TestParameterizedQueryBuilder --tests org.sensorhub.impl.datastore.postgis.store.obs.TestObservationKeysetIterator --tests org.sensorhub.impl.datastore.postgis.store.obs.TestLazyTieredStreamLifecycle --tests org.sensorhub.impl.datastore.postgis.connection.TestCancellableConnectionScope --tests org.sensorhub.impl.datastore.postgis.archive.TestCqlMutatedGenerationCountCache || exit /b 1

call gradlew.bat --no-parallel :osh-core:sensorhub-service-consys:test --tests org.sensorhub.impl.service.consys.TestRestApiServletClientDisconnect :sensorhub-service-mqtt-hivemq:test --tests org.sensorhub.impl.service.hivemq.TestWebSocketProxyDisconnect :sensorhub-service-oscar:test :sensorhub-security-basic-session:test :sensorhub-service-bucket:test :sensorhub-service-dailyfile-journal:test :sensorhub-process-ocr:test :sensorhub-system-lane:test || exit /b 1

call gradlew.bat --no-parallel :sensorhub-utils-rad:test --tests org.sensorhub.impl.utils.rad.cambio.CambioTempDirectoryTest --tests org.sensorhub.impl.utils.rad.dailyfile.DailyFileAppenderTest --tests org.sensorhub.impl.utils.rad.eml.EmlArchiveAndRuntimeTest --tests org.sensorhub.impl.utils.rad.webid.SpectroscopyAndTrustRegistryTest --tests org.sensorhub.impl.utils.rad.output.OccupancyOutputConcurrencyTest || exit /b 1

call gradlew.bat --no-parallel :sensorhub-driver-aspect:test --tests com.botts.impl.sensor.aspect.MessageHandlerJournalTest :sensorhub-driver-ffmpeg:test --tests org.sensorhub.impl.sensor.ffmpeg.controls.FileControlPublicationTest --tests org.sensorhub.impl.sensor.ffmpeg.controls.HLSControlHandlerRegistryTest --tests org.sensorhub.impl.sensor.ffmpeg.MediaMtxSidecarManagerTest --tests org.sensorhub.impl.sensor.ffmpeg.FFMPEGSensorReconnectTest --tests org.sensorhub.impl.sensor.ffmpeg.controls.hls.HlsStreamHandlerTest --tests org.sensorhub.impl.sensor.ffmpeg.outputs.FileOutputHlsOptionsTest --tests org.sensorhub.impl.sensor.ffmpeg.outputs.FileOutputTimestampNormalizerTest --tests org.sensorhub.mpegts.MpegTsProcessorTranscodeTimingTest :sensorhub-driver-rapiscan:test --tests com.botts.impl.sensor.rapiscan.MessageHandlerJournalTest --tests com.botts.impl.sensor.rapiscan.MessageHandlerTest :sensorhub-driver-rs350:test --tests com.botts.impl.sensor.rs350.MessageHandlerJournalTest || exit /b 1

call gradlew.bat build -x test -x osgi || exit /b 1

dir /b "build\distributions\oscar-*.zip" >nul 2>&1 || (
    echo ERROR: The OSCAR connected release ZIP was not produced. 1>&2
    exit /b 1
)

echo OSCAR connected release created in build\distributions.
exit /b 0

:viewer_build_failed
set "BUILD_EXIT_CODE=%errorlevel%"
popd
exit /b %BUILD_EXIT_CODE%

:build_oscar_ctl_target
setlocal
set "TARGET_OS=%~1"
set "TARGET_ARCH=%~2"
set "TARGET_SUFFIX=%~3"
set "CGO_ENABLED=0"
set "GOOS=%TARGET_OS%"
set "GOARCH=%TARGET_ARCH%"
pushd "oscar-ctl" || (
    endlocal
    exit /b 1
)
go.exe build -trimpath -ldflags="-s -w" -o "..\build\oscar-ctl\bin\oscar-ctl-%TARGET_OS%-%TARGET_ARCH%%TARGET_SUFFIX%" ./cmd/oscar-ctl
set "GO_EXIT_CODE=%errorlevel%"
popd
endlocal & exit /b %GO_EXIT_CODE%
