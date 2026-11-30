cmake_minimum_required(VERSION 3.22)
project(tsyncpanel LANGUAGES CXX)

set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)

# Every toolkit part is required: a package without the popup has a tray icon
# that opens nothing (frontends/linux-panel.md §1).
find_package(Qt6 6.5 REQUIRED COMPONENTS Core Gui Qml Quick QuickControls2 DBus)
find_package(LayerShellQt REQUIRED)
# Imported by the pages at run time, and found here so that a build machine
# without it fails rather than a user's desktop.
find_package(KF6Kirigami REQUIRED)
qt_standard_project_setup(REQUIRES 6.5)

include(GNUInstallDirs)
qt_add_executable(tsync-panel main.cpp popup.cpp tray.cpp)
qt_add_qml_module(tsync-panel
  URI Tsync.Panel
  VERSION 1.0
  QML_FILES
    qml/Main.qml
    qml/Overview.qml
    qml/Activity.qml
    qml/VaultPage.qml
    qml/Details.qml
    qml/Warnings.qml
    qml/Section.qml
    qml/InfoRow.qml
    qml/Meter.qml
    qml/PageHeader.qml
    qml/report.js
    qml/format.js)
target_link_libraries(tsync-panel PRIVATE
  Qt6::Gui Qt6::Qml Qt6::Quick Qt6::QuickControls2 Qt6::DBus LayerShellQt::Interface)
install(TARGETS tsync-panel DESTINATION ${CMAKE_INSTALL_BINDIR})

# The popup's pages against a stand-in for the tray (frontends/linux-panel.md §6).
find_program(DBUS_RUN_SESSION dbus-run-session REQUIRED)
enable_testing()
qt_add_executable(fake_tray tests/fake_tray.cpp)
target_link_libraries(fake_tray PRIVATE Qt6::Core Qt6::DBus)
add_test(NAME pages
  COMMAND ${DBUS_RUN_SESSION} --config-file=${CMAKE_CURRENT_SOURCE_DIR}/tests/bus.conf --
    $<TARGET_FILE:fake_tray> ${CMAKE_CURRENT_SOURCE_DIR}/tests/fixtures ${CMAKE_CURRENT_BINARY_DIR} $<TARGET_FILE:tsync-panel>)
