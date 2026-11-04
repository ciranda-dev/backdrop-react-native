cmake_minimum_required(VERSION 3.22)
project(ciranda_backdrop C)

if(NOT LITERT_HEADERS)
  message(FATAL_ERROR "LITERT_HEADERS is not set (build.gradle unpacks them from the LiteRT AAR)")
endif()

add_library(ciranda_backdrop SHARED src/main/cpp/backdrop.c)
set_target_properties(ciranda_backdrop PROPERTIES C_STANDARD 11 C_VISIBILITY_PRESET hidden)
target_include_directories(ciranda_backdrop PRIVATE ${LITERT_HEADERS})
target_compile_options(ciranda_backdrop PRIVATE -O3 -Wall -Wextra -Wno-unused-parameter)
# libtensorflowlite_jni.so is not linked: backdrop.c finds LiteRT's C API with dlsym once Java has
# loaded it. 16 KB pages (Google Play, Android 15)
target_link_libraries(ciranda_backdrop PRIVATE android jnigraphics log dl m)
target_link_options(ciranda_backdrop PRIVATE "-Wl,-z,max-page-size=16384")
