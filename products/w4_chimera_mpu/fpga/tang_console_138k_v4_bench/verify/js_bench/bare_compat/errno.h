/* SPDX-License-Identifier: Apache-2.0 */
#ifndef _JS_BARE_ERRNO_H_
#define _JS_BARE_ERRNO_H_
#include_next <errno.h>
#ifndef ETIMEDOUT
#define ETIMEDOUT 110
#endif
#endif
