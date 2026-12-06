# SPDX-License-Identifier: BSD-3-Clause
# Writes an image's etc/release (about(4)): an ndb record of what the build is,
# only if it changed, so an unchanged image isn't rebuilt. Run with
# -DOUT= -DSRC= (the source tree) -DARCH= -DMACHINE= and -DSOC= (may be empty).
execute_process(COMMAND git rev-parse --short=10 HEAD WORKING_DIRECTORY ${SRC}
                OUTPUT_VARIABLE _commit OUTPUT_STRIP_TRAILING_WHITESPACE ERROR_QUIET)
execute_process(COMMAND git log -1 --format=%cs WORKING_DIRECTORY ${SRC}
                OUTPUT_VARIABLE _date OUTPUT_STRIP_TRAILING_WHITESPACE ERROR_QUIET)
if(_commit STREQUAL "")
  set(_commit unknown)
endif()
if(_date STREQUAL "")
  set(_date unknown)
endif()
set(_text "name=VectraOS commit=${_commit} date=${_date} kernel=croi arch=${ARCH} machine='${MACHINE}'")
if(NOT SOC STREQUAL "")
  string(APPEND _text " soc='${SOC}'")
endif()
string(APPEND _text "\n")
set(_old "")
if(EXISTS ${OUT})
  file(READ ${OUT} _old)
endif()
if(NOT _old STREQUAL _text)
  file(WRITE ${OUT} "${_text}")
endif()
