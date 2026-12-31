// LCModules entry point: standalone "Modules" tab replacing
// LiveContainer's stock tweaks page (disable the stock tab in
// LC's UIAddOn settings). Place in Documents/Tweaks/UIAddOns.

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#include <dlfcn.h>
#include <fcntl.h>
#include <mach-o/fat.h>
#include <mach-o/loader.h>
#include <stdbool.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

extern UIViewController *LCModulesTabViewController(void);
extern void LCModulesStart(void);

@interface LCUITweakHelper : NSObject
+ (void)registerTabBarItem:(UIViewController * (^)(void))vcBuilder
                       tag:(NSString *)tag
                tabBarText:(NSString *)tabBarText
         tabBarSystemImage:(NSString *)tabBarSystemImage;
@end

static BOOL LCModulesIsPrimaryLiveContainer(void) {
    NSArray *urlTypes = NSBundle.mainBundle.infoDictionary[@"CFBundleURLTypes"];
    for (NSDictionary *urlType in urlTypes) {
        for (NSString *scheme in urlType[@"CFBundleURLSchemes"]) {
            if ([scheme isEqualToString:@"livecontainer"]) return YES;
        }
    }
    return NO;
}

__attribute__((constructor))
static void LCModulesConstructor(void) {
    Dl_info info;
    if (!dladdr((const void *)&LCModulesConstructor, &info) || !info.dli_fname) return;
    NSString *parent = [@(info.dli_fname).stringByDeletingLastPathComponent lastPathComponent];
    if (![parent isEqualToString:@"UIAddOns"]) return;
    Class helper = NSClassFromString(@"LCUITweakHelper");
    if (!helper || !LCModulesIsPrimaryLiveContainer()) return;
    NSString *language = NSLocale.preferredLanguages.firstObject ?: @"";
    [helper registerTabBarItem:^UIViewController *{
        return LCModulesTabViewController();
    } tag:@"lcmodules"
     tabBarText:[language hasPrefix:@"zh"] ? @"模块" : @"Modules"
     tabBarSystemImage:@"puzzlepiece.extension"];
    // Scan now so the unsigned-count badge shows before opening.
    dispatch_async(dispatch_get_main_queue(), ^{
        LCModulesStart();
    });
}

const char *LCModulesOwnPath(void) {
    Dl_info info;
    if (dladdr((const void *)&LCModulesOwnPath, &info) && info.dli_fname) {
        return info.dli_fname;
    }
    return NULL;
}

// Same validity check LiveContainer uses: register the code
// signature blob with the kernel, then F_CHECK_LV.
static bool LCModulesCheckSlice(int fd, const uint8_t *base, size_t size,
                                uint64_t sliceOffset) {
    if (sliceOffset + sizeof(struct mach_header_64) > size) return false;
    const struct mach_header_64 *header =
        (const struct mach_header_64 *)(base + sliceOffset);
    if (header->magic != MH_MAGIC_64 || header->cputype != CPU_TYPE_ARM64) {
        return false;
    }
    const uint8_t *ptr = base + sliceOffset + sizeof(struct mach_header_64);
    const struct linkedit_data_command *sig = NULL;
    for (uint32_t i = 0; i < header->ncmds; i++) {
        const struct load_command *cmd = (const struct load_command *)ptr;
        if (cmd->cmdsize < sizeof(struct load_command)) break;
        if (cmd->cmd == LC_CODE_SIGNATURE) {
            sig = (const struct linkedit_data_command *)cmd;
            break;
        }
        ptr += cmd->cmdsize;
    }
    if (!sig) return false;
    fsignatures_t siginfo;
    memset(&siginfo, 0, sizeof(siginfo));
    siginfo.fs_file_start = (off_t)sliceOffset;
    siginfo.fs_blob_start = (void *)(long)sig->dataoff;
    siginfo.fs_blob_size = sig->datasize;
    if (fcntl(fd, F_ADDFILESIGS_RETURN, &siginfo) == -1) return false;
    char message[512];
    memset(message, 0, sizeof(message));
    fchecklv_t check;
    memset(&check, 0, sizeof(check));
    check.lv_error_message_size = sizeof(message);
    check.lv_error_message = message;
    check.lv_file_start = (off_t)sliceOffset;
    return fcntl(fd, F_CHECK_LV, &check) == 0;
}

bool LCModulesCheckSignature(const char *path) {
    int fd = open(path, O_RDONLY);
    if (fd < 0) return false;
    struct stat st;
    if (fstat(fd, &st) != 0 || st.st_size <= 0) { close(fd); return false; }
    size_t size = (size_t)st.st_size;
    const uint8_t *base = mmap(NULL, size, PROT_READ, MAP_PRIVATE, fd, 0);
    if (base == MAP_FAILED) { close(fd); return false; }
    bool ok = false;
    uint32_t magic = 0;
    if (size >= 4) memcpy(&magic, base, 4);
    if (magic == FAT_CIGAM || magic == FAT_MAGIC) {
        const struct fat_header *fat = (const struct fat_header *)base;
        uint32_t count = OSSwapBigToHostInt32(fat->nfat_arch);
        const struct fat_arch *archs =
            (const struct fat_arch *)(base + sizeof(struct fat_header));
        for (uint32_t i = 0; i < count && !ok; i++) {
            if (OSSwapBigToHostInt32((uint32_t)archs[i].cputype)
                    != CPU_TYPE_ARM64) continue;
            uint64_t offset = OSSwapBigToHostInt32(archs[i].offset);
            ok = LCModulesCheckSlice(fd, base, size, offset);
        }
    } else {
        ok = LCModulesCheckSlice(fd, base, size, 0);
    }
    munmap((void *)base, size);
    close(fd);
    return ok;
}
