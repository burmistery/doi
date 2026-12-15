/*
 * Конфигурация lwext4 для Stead (спайк ext4).
 * Собирается SwiftPM напрямую из .c, без cmake/Makefile.
 * Полный ext4: журнал, extents, xattr; blockdev — файл образа.
 */
#ifndef GENERATED_EXT4_CONFIG_H_
#define GENERATED_EXT4_CONFIG_H_

#define CONFIG_EXT_FEATURE_SET_LVL 4 /* F_SET_EXT4 */
#define CONFIG_JOURNALING_ENABLE 1
#define CONFIG_XATTR_ENABLE 1
#define CONFIG_EXTENTS_ENABLE 1

#define CONFIG_HAVE_OWN_ERRNO 0
#define CONFIG_HAVE_OWN_OFLAGS 0
#define CONFIG_HAVE_OWN_ASSERT 0
#define CONFIG_DEBUG_PRINTF 0
#define CONFIG_DEBUG_ASSERT 0
#define CONFIG_BLOCK_DEV_ENABLE_STATS 0
#define CONFIG_BLOCK_DEV_CACHE_SIZE 16
#define CONFIG_EXT4_MAX_BLOCKDEV_NAME 32
#define CONFIG_EXT4_BLOCKDEVS_COUNT 4
#define CONFIG_EXT4_MAX_MP_NAME 32
#define CONFIG_EXT4_MOUNTPOINTS_COUNT 4
#define CONFIG_MAX_TRUNCATE_SIZE (16ul * 1024ul * 1024ul)

#endif /* GENERATED_EXT4_CONFIG_H_ */
