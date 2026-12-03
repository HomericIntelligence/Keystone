if(NOT DEFINED FLEET_BUILD_DIR
   OR NOT DEFINED FLEET_LIBDIR
   OR NOT DEFINED FLEET_BINDIR)
  message(FATAL_ERROR "Fleet install test requires its build and library paths")
endif()

string(
  RANDOM
  LENGTH 16
  ALPHABET 0123456789abcdef suffix)
set(prefix "${FLEET_BUILD_DIR}/fleet-install-${suffix}")
execute_process(
  COMMAND "${CMAKE_COMMAND}" --install "${FLEET_BUILD_DIR}" --prefix "${prefix}"
          --component keystone
  RESULT_VARIABLE installed
  OUTPUT_VARIABLE install_output
  ERROR_VARIABLE install_error)
if(NOT installed EQUAL 0)
  message(
    FATAL_ERROR "Runtime install failed: ${install_output}${install_error}")
endif()

file(GLOB dependencies "${prefix}/${FLEET_LIBDIR}/libnats*.so*"
     "${prefix}/${FLEET_LIBDIR}/libnats*.dylib")
if(NOT dependencies)
  message(
    FATAL_ERROR "Runtime component does not contain its shared NATS dependency")
endif()

set(gateway "${prefix}/${FLEET_BINDIR}/keystone-fleet-gateway")
file(
  GET_RUNTIME_DEPENDENCIES
  EXECUTABLES
  "${gateway}"
  DIRECTORIES
  "${prefix}/${FLEET_LIBDIR}"
  RESOLVED_DEPENDENCIES_VAR
  resolved_dependencies
  UNRESOLVED_DEPENDENCIES_VAR
  unresolved_dependencies)
if(unresolved_dependencies)
  message(
    FATAL_ERROR
      "Installed gateway has unresolved dependencies: ${unresolved_dependencies}"
  )
endif()
set(nats_dependency "")
foreach(dependency IN LISTS resolved_dependencies)
  if(dependency MATCHES "/libnats[^/]*\\.(so(\\..*)?|dylib)$")
    set(nats_dependency "${dependency}")
  endif()
endforeach()
if(NOT nats_dependency)
  message(FATAL_ERROR "Installed gateway does not resolve its NATS dependency")
endif()
file(REAL_PATH "${prefix}" install_prefix)
file(REAL_PATH "${nats_dependency}" nats_dependency)
file(RELATIVE_PATH nats_location "${install_prefix}" "${nats_dependency}")
if(IS_ABSOLUTE "${nats_location}" OR nats_location MATCHES "^\\.\\.")
  message(
    FATAL_ERROR
      "Installed gateway resolves NATS outside its component: ${nats_dependency}"
  )
endif()

execute_process(
  COMMAND
    "${CMAKE_COMMAND}" -E env --unset=LD_LIBRARY_PATH --unset=DYLD_LIBRARY_PATH
    --unset=DYLD_FALLBACK_LIBRARY_PATH "${gateway}" --help
  WORKING_DIRECTORY "${prefix}"
  RESULT_VARIABLE started
  OUTPUT_VARIABLE help
  ERROR_VARIABLE start_error)
if(NOT started EQUAL 0 OR NOT help MATCHES "keystone-fleet-gateway")
  message(FATAL_ERROR "Installed gateway did not start: ${help}${start_error}")
endif()
file(REMOVE_RECURSE "${prefix}")
