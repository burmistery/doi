#ifndef STEAD_CZLIB_SHIM_H
#define STEAD_CZLIB_SHIM_H

// zlib есть на iOS, но Swift-модуля для неё нет: подключаем через system library.
#include <zlib.h>

#endif
