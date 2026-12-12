cmake_minimum_required(VERSION 3.21)
project(WovenBrowser LANGUAGES C CXX OBJCXX)
set(CMAKE_CXX_STANDARD 20)
set(CMAKE_OBJCXX_STANDARD 20)
set(CMAKE_MODULE_PATH "${CEF_ROOT}/cmake")
find_package(CEF REQUIRED)
add_subdirectory("${CEF_LIBCEF_DLL_WRAPPER_PATH}" libcef_dll_wrapper)
add_library(WovenBrowser STATIC WMBrowserBridge.mm)
target_include_directories(WovenBrowser PRIVATE "${CEF_ROOT}")
target_compile_options(WovenBrowser PRIVATE -fobjc-arc)
target_compile_definitions(WovenBrowser PRIVATE CEF_USE_SANDBOX)
add_executable(WovenBrowserHelper Helper.cc)
target_include_directories(WovenBrowserHelper PRIVATE "${CEF_ROOT}")
target_link_libraries(WovenBrowserHelper PRIVATE libcef_dll_wrapper "-framework Cocoa" "-framework Security")

# State-machine tests compile the production bridge with CEF entry points
# substituted. They never load Chromium, create a profile, or use Keychain.
add_executable(WovenBrowserLifecycleTests EXCLUDE_FROM_ALL
  ../../scripts/test-support/BrowserLifecycleTests.mm)
target_include_directories(WovenBrowserLifecycleTests PRIVATE "${CEF_ROOT}")
target_compile_options(WovenBrowserLifecycleTests PRIVATE -fobjc-arc)
target_link_libraries(WovenBrowserLifecycleTests PRIVATE libcef_dll_wrapper "-framework Cocoa" "-framework Security")

# Opt-in live Chromium fixture: fake Keychain, disposable profile, loopback only.
# Only this synthetic fixture has a password store. The shipping renderer
# must not collect form submissions or offer saves it cannot perform.
add_executable(WovenPasswordFixtureHelper EXCLUDE_FROM_ALL Helper.cc PasswordRenderer.cc)
target_include_directories(WovenPasswordFixtureHelper PRIVATE "${CEF_ROOT}")
target_compile_definitions(WovenPasswordFixtureHelper PRIVATE WOVEN_PASSWORD_FIXTURE)
target_link_libraries(WovenPasswordFixtureHelper PRIVATE libcef_dll_wrapper "-framework Cocoa" "-framework Security")
add_executable(WovenBrowserPasswordTests EXCLUDE_FROM_ALL
  ../../scripts/test-support/BrowserPasswordTests.mm)
add_dependencies(WovenBrowserPasswordTests WovenPasswordFixtureHelper)
target_include_directories(WovenBrowserPasswordTests PRIVATE "${CEF_ROOT}")
target_compile_options(WovenBrowserPasswordTests PRIVATE -fobjc-arc)
target_compile_definitions(WovenBrowserPasswordTests PRIVATE WOVEN_BROWSER_TESTING)
target_link_libraries(WovenBrowserPasswordTests PRIVATE libcef_dll_wrapper "-framework Cocoa" "-framework Security")

add_executable(WovenBrowserAutomationTests EXCLUDE_FROM_ALL
  ../../scripts/test-support/BrowserAutomationTests.mm)
target_include_directories(WovenBrowserAutomationTests PRIVATE "${CEF_ROOT}")
target_compile_options(WovenBrowserAutomationTests PRIVATE -fobjc-arc)
target_compile_definitions(WovenBrowserAutomationTests PRIVATE WOVEN_BROWSER_TESTING)
target_link_libraries(WovenBrowserAutomationTests PRIVATE libcef_dll_wrapper "-framework Cocoa" "-framework Security")
