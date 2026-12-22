# z80-core - Z80 CPU emulation in C and in Cortex-M33 assembly
#
# Copyright (c) 2026 Mikhail Matveev <xtreme@rh1.tech>
# SPDX-License-Identifier: GPL-3.0-or-later
#
# add_subdirectory(z80-core)
# target_link_libraries(app z80_core)
#
# An INTERFACE library: the sources are compiled with the application's own
# definitions (Z80_CONFIG_H, Z80_PAGE_TABLE...), which they depend on.
cmake_minimum_required(VERSION 3.13)
if(NOT PROJECT_NAME)
    project(z80-core C)
endif()

if(CMAKE_SYSTEM_PROCESSOR MATCHES "cortex-m33|armv8-m.main" OR PICO_RP2350)
    set(Z80_CORE_ASM_DEFAULT ON)
else()
    set(Z80_CORE_ASM_DEFAULT OFF)
endif()
option(Z80_CORE_ASM "Use the Cortex-M33 assembly core" ${Z80_CORE_ASM_DEFAULT})

add_library(z80_core INTERFACE)
target_include_directories(z80_core INTERFACE ${CMAKE_CURRENT_LIST_DIR}/include)
target_sources(z80_core INTERFACE ${CMAKE_CURRENT_LIST_DIR}/src/z80.c)
if(Z80_CORE_ASM)
    target_sources(z80_core INTERFACE ${CMAKE_CURRENT_LIST_DIR}/src/z80_run_m33.S)
else()
    target_sources(z80_core INTERFACE ${CMAKE_CURRENT_LIST_DIR}/src/z80_run.c)
endif()
