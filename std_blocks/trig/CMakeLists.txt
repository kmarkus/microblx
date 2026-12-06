set(MOD_NAME trig)

set(MOD_SRC_DIR ${CMAKE_SOURCE_DIR}/std_blocks/${MOD_NAME})
set(MOD_BUILD_DIR ${CMAKE_BINARY_DIR}/std_blocks/${MOD_NAME})

# HAVE_STRUCT_SCHED_ATTR, HAVE_SCHED_FLAG_DL_OVERRUN,
# HAVE_PTHREAD_SETNAME_NP, HAVE_PTHREAD_SETAFFINITY_NP and HAVE_GPIO_V2
# are detected in the top level CMakeLists.txt.

file(MAKE_DIRECTORY ${MOD_BUILD_DIR}/types)

set(MOD_HDRS
  ${MOD_SRC_DIR}/types/ptrig_period.h
  ${MOD_SRC_DIR}/types/ptrig_deadline.h)

set(MOD_HDRS_GEN
  ${MOD_BUILD_DIR}/types/ptrig_period.h.hexarr
  ${MOD_BUILD_DIR}/types/ptrig_deadline.h.hexarr)

generate_hexarr(${MOD_SRC_DIR}/types/ptrig_period.h   ${MOD_BUILD_DIR}/types/ptrig_period.h.hexarr)
generate_hexarr(${MOD_SRC_DIR}/types/ptrig_deadline.h ${MOD_BUILD_DIR}/types/ptrig_deadline.h.hexarr)

set(COMMON_SRCS ${MOD_SRC_DIR}/common.c ${MOD_SRC_DIR}/common.h )
set(RTTHREAD_SRCS ${MOD_SRC_DIR}/rtthread.c ${MOD_SRC_DIR}/rtthread.h )

# trig
add_library(trig MODULE  ${MOD_SRC_DIR}/trig.c ${COMMON_SRCS})
target_include_directories(trig PRIVATE ${CMAKE_SOURCE_DIR}/libubx/ ${MOD_BUILD_DIR} )
target_compile_options(trig PRIVATE ${UBX_MODE_CFLAGS})
target_link_libraries(trig PRIVATE ubx)

set_target_properties(trig
  PROPERTIES
  POSITION_INDEPENDENT_CODE ON
  PREFIX ""
  OUTPUT_NAME "trig"
)

# ptrig
add_library(ptrig MODULE  ${MOD_SRC_DIR}/ptrig.c ${COMMON_SRCS} ${RTTHREAD_SRCS} ${MOD_HDRS_GEN})
target_include_directories(ptrig PRIVATE ${CMAKE_SOURCE_DIR}/libubx/ ${MOD_BUILD_DIR} )
target_compile_options(ptrig PRIVATE ${UBX_MODE_CFLAGS})
target_link_libraries(ptrig PRIVATE ubx)
# deadline overruns send SIGXCPU to the process, also while the thread
# exits: keep sigxcpu_handler mapped after dlclose
target_link_options(ptrig PRIVATE "LINKER:-z,nodelete")

if(HAVE_STRUCT_SCHED_ATTR)
  target_compile_definitions(ptrig PRIVATE HAVE_STRUCT_SCHED_ATTR)
endif()
if(HAVE_SCHED_FLAG_DL_OVERRUN)
  target_compile_definitions(ptrig PRIVATE HAVE_SCHED_FLAG_DL_OVERRUN)
endif()
if(HAVE_PTHREAD_SETNAME_NP)
  target_compile_definitions(ptrig PRIVATE CONFIG_PTHREAD_SETNAME _GNU_SOURCE)
endif()
if(HAVE_PTHREAD_SETAFFINITY_NP)
  target_compile_definitions(ptrig PRIVATE CONFIG_PTHREAD_SETAFFINITY)
endif()

set_target_properties(ptrig
  PROPERTIES
  POSITION_INDEPENDENT_CODE ON
  PREFIX ""
  OUTPUT_NAME "ptrig"
  PUBLIC_HEADER "${MOD_HDRS}"
)

# fdtrig
add_library(fdtrig MODULE  ${MOD_SRC_DIR}/fdtrig.c ${COMMON_SRCS} ${RTTHREAD_SRCS})
target_include_directories(fdtrig PRIVATE ${CMAKE_SOURCE_DIR}/libubx/ ${MOD_SRC_DIR} )
target_compile_options(fdtrig PRIVATE ${UBX_MODE_CFLAGS})
target_link_libraries(fdtrig PRIVATE ubx)

# _GNU_SOURCE for ppoll
target_compile_definitions(fdtrig PRIVATE _GNU_SOURCE)
if(HAVE_GPIO_V2)
  target_compile_definitions(fdtrig PRIVATE HAVE_GPIO_V2)
endif()
if(HAVE_PTHREAD_SETNAME_NP)
  target_compile_definitions(fdtrig PRIVATE CONFIG_PTHREAD_SETNAME)
endif()
if(HAVE_PTHREAD_SETAFFINITY_NP)
  target_compile_definitions(fdtrig PRIVATE CONFIG_PTHREAD_SETAFFINITY)
endif()

set_target_properties(fdtrig
  PROPERTIES
  POSITION_INDEPENDENT_CODE ON
  PREFIX ""
  OUTPUT_NAME "fdtrig"
)

install(
  TARGETS trig ptrig fdtrig
  LIBRARY DESTINATION ${UBX_MOD_DIR} COMPONENT libraries
  PUBLIC_HEADER DESTINATION ${CMAKE_INSTALL_INCLUDEDIR}/ubx/ COMPONENT dev
)
