
#include "platform/ios_files.h"

#include "platform/recent_discs.h"

#include <SDL3/SDL.h>

#if defined(SDL_PLATFORM_IOS)
#import <UIKit/UIKit.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include <objc/message.h>
#include <objc/runtime.h>

typedef void (^GT3RPickerHandler)(NSArray<NSURL*>* urls);

@interface GT3RDocumentPickerDelegate : NSObject <UIDocumentPickerDelegate>
@property(nonatomic, copy) GT3RPickerHandler handler;
@end

@implementation GT3RDocumentPickerDelegate

- (void)documentPicker:(UIDocumentPickerViewController*)controller
 didPickDocumentsAtURLs:(NSArray<NSURL*>*)urls {
    if (self.handler) self.handler(urls);
}

- (void)documentPickerWasCancelled:(UIDocumentPickerViewController*)controller {
    if (self.handler) self.handler(nil);
}

@end
#endif

#include <map>
#include <utility>
#include <vector>

namespace gt3r::platform {

#if defined(SDL_PLATFORM_IOS)
namespace {

id send(id obj, const char* sel) {
    return reinterpret_cast<id (*)(id, SEL)>(objc_msgSend)(obj, sel_registerName(sel));
}

id send(id obj, const char* sel, id arg) {
    return reinterpret_cast<id (*)(id, SEL, id)>(objc_msgSend)(obj, sel_registerName(sel), arg);
}

void call(id obj, const char* sel) {
    reinterpret_cast<void (*)(id, SEL)>(objc_msgSend)(obj, sel_registerName(sel));
}

void call(id obj, const char* sel, id arg) {
    reinterpret_cast<void (*)(id, SEL, id)>(objc_msgSend)(obj, sel_registerName(sel), arg);
}

void call(id obj, const char* sel, id a, id b) {
    reinterpret_cast<void (*)(id, SEL, id, id)>(objc_msgSend)(obj, sel_registerName(sel), a, b);
}

void call(id obj, const char* sel, BOOL arg) {
    reinterpret_cast<void (*)(id, SEL, BOOL)>(objc_msgSend)(obj, sel_registerName(sel), arg);
}

bool ask(id obj, const char* sel) {
    return reinterpret_cast<BOOL (*)(id, SEL)>(objc_msgSend)(obj, sel_registerName(sel));
}

id cls(const char* name) {
    return reinterpret_cast<id>(objc_getClass(name));
}

id ns_string(const std::string& s) {
    return reinterpret_cast<id (*)(id, SEL, const char*)>(objc_msgSend)(
        cls("NSString"), sel_registerName("stringWithUTF8String:"), s.c_str());
}

std::string utf8(id ns_str) {
    const char* s = ns_str
        ? reinterpret_cast<const char* (*)(id, SEL)>(objc_msgSend)(ns_str, sel_registerName("UTF8String"))
        : nullptr;
    return s ? s : "";
}

constexpr const char* kBookmarksKey = "GT3RFileBookmarks";

id bookmarks() {
    return send(send(cls("NSUserDefaults"), "standardUserDefaults"),
                "dictionaryForKey:", ns_string(kBookmarksKey));
}

void store_bookmark(id url, const std::string& path, const std::string& old_path = {}) {
    id data = reinterpret_cast<id (*)(id, SEL, unsigned long, id, id, id*)>(objc_msgSend)(
        url, sel_registerName("bookmarkDataWithOptions:includingResourceValuesForKeys:relativeToURL:error:"),
        0UL, nullptr, nullptr, nullptr);

    if (!data) return;

    id defaults = send(cls("NSUserDefaults"), "standardUserDefaults");
    id old = bookmarks();
    id dict = old ? send(old, "mutableCopy")
                  : send(send(cls("NSMutableDictionary"), "alloc"), "init");

    if (!old_path.empty()) call(dict, "removeObjectForKey:", ns_string(old_path));
    call(dict, "setObject:forKey:", data, ns_string(path));
    call(defaults, "setObject:forKey:", dict, ns_string(kBookmarksKey));
    call(dict, "release");
}

id bookmark_of(const std::string& path) {
    id dict = bookmarks();
    return dict ? send(dict, "objectForKey:", ns_string(path)) : nullptr;
}

std::string resume_bookmark(const std::string& path, id data) {
    BOOL stale = NO;
    id url = reinterpret_cast<id (*)(id, SEL, id, unsigned long, id, BOOL*, id*)>(objc_msgSend)(
        cls("NSURL"),
        sel_registerName("URLByResolvingBookmarkData:options:relativeToURL:bookmarkDataIsStale:error:"),
        data, 0UL, nullptr, &stale, nullptr);

    if (!url) return "";

    ask(url, "startAccessingSecurityScopedResource");

    std::string now = utf8(send(url, "path"));
    if (now.empty()) return "";

    if (stale || now != path) store_bookmark(url, now, path);
    return now;
}

std::string restored_path(const std::string& saved, const std::string& data_dir) {
    if (id data = bookmark_of(saved)) {
        std::string now = resume_bookmark(saved, data);
        return now.empty() ? saved : now;
    }

    return rebase_app_container_path(saved, data_dir);
}

// One picker at a time. The delegate is retained for the app's lifetime.
bool g_picking = false;
GT3RDocumentPickerDelegate* g_delegate = nil;

GT3RDocumentPickerDelegate* picker_delegate(std::function<void(std::string)> done) {
    if (g_delegate) {
        [g_delegate release];
        g_delegate = nil;
    }

    g_delegate = [[GT3RDocumentPickerDelegate alloc] init];

    g_delegate.handler = ^(NSArray<NSURL*>* urls) {
        std::string path;
        NSURL* url = urls.firstObject;

        if (url) {
            [url startAccessingSecurityScopedResource];

            const char* file_path = url.path.UTF8String;
            if (file_path) path = file_path;

            const char* own = SDL_GetUserFolder(SDL_FOLDER_DOCUMENTS);

            if (!path.empty() && !same_app_container(path, own ? own : "")) {
                store_bookmark(url, path);
            }
        }

        g_picking = false;
        if (done) done(std::move(path));
    };

    return g_delegate;
}

id content_types(const SDL_DialogFileFilter* filters, int count) {
    id types = send(cls("NSMutableArray"), "array");

    for (int i = 0; i < count; ++i) {
        std::string pattern = filters[i].pattern ? filters[i].pattern : "";

        for (size_t at = 0; at <= pattern.size();) {
            size_t end = pattern.find(';', at);
            if (end == std::string::npos) end = pattern.size();

            std::string ext = pattern.substr(at, end - at);
            at = end + 1;

            if (ext.empty()) continue;

            id type = ext == "*"
                ? send(cls("UTType"), "typeWithIdentifier:", ns_string("public.data"))
                : send(cls("UTType"), "typeWithFilenameExtension:", ns_string(ext));

            if (type) call(types, "addObject:", type);
        }
    }

    return types;
}

} // namespace
#endif

#if defined(SDL_PLATFORM_IOS)
namespace {

bool present_picker(SDL_Window* window, id types, std::function<void(std::string path)> done) {
    if (g_picking || !window) return false;

    id ui_window = static_cast<id>(
        SDL_GetPointerProperty(SDL_GetWindowProperties(window),
                               SDL_PROP_WINDOW_UIKIT_WINDOW_POINTER, nullptr));

    id vc = ui_window ? send(ui_window, "rootViewController") : nullptr;

    while (vc && send(vc, "presentedViewController")) {
        vc = send(vc, "presentedViewController");
    }

    if (!vc) return false;

    id picker = reinterpret_cast<id (*)(id, SEL, id, BOOL)>(objc_msgSend)(
        send(cls("UIDocumentPickerViewController"), "alloc"),
        sel_registerName("initForOpeningContentTypes:asCopy:"), types, NO);

    if (!picker) return false;

    [picker setDelegate:picker_delegate(std::move(done))];
    call(picker, "setAllowsMultipleSelection:", NO);

    g_picking = true;

    reinterpret_cast<void (*)(id, SEL, id, BOOL, id)>(objc_msgSend)(
        vc, sel_registerName("presentViewController:animated:completion:"),
        picker, YES, nullptr);

    call(picker, "release");

    return true;
}

} // namespace
#endif

bool show_document_picker(SDL_Window* window, const SDL_DialogFileFilter* filters, int count,
                          std::function<void(std::string path)> done) {
#if defined(SDL_PLATFORM_IOS)
    return present_picker(window, content_types(filters, count), std::move(done));
#else
    (void)window, (void)filters, (void)count, (void)done;
    return false;
#endif
}

bool show_folder_picker(SDL_Window* window, std::function<void(std::string path)> done) {
#if defined(SDL_PLATFORM_IOS)
    id types = send(cls("NSMutableArray"), "array");

    if (id folder = send(cls("UTType"), "typeWithIdentifier:", ns_string("public.folder"))) {
        call(types, "addObject:", folder);
    }

    return present_picker(window, types, std::move(done));
#else
    (void)window, (void)done;
    return false;
#endif
}

bool restore_disc_access(IniDocument& cfg, const std::string& data_dir) {
#if defined(SDL_PLATFORM_IOS)
    std::map<std::string, std::string> resumed;

    auto restore = [&](const std::string& saved) {
        auto [it, added] = resumed.try_emplace(saved);
        if (added) it->second = restored_path(saved, data_dir);
        return it->second;
    };

    bool changed = false;

    if (auto disc = cfg.get("game", "disc"); disc && !disc->empty()) {
        if (std::string path = restore(*disc); path != *disc) {
            cfg.set("game", "disc", path);
            changed = true;
        }
    }

    const std::vector<std::string> list = load_recent_discs(cfg);
    std::vector<std::string> now;

    for (const std::string& p : list) now.push_back(restore(p));

    if (now != list) {
        save_recent_discs(cfg, now);
        changed = true;
    }

    return changed;
#else
    (void)cfg, (void)data_dir;
    return false;
#endif
}

bool restore_folder_access(IniDocument& cfg, const char* section, const char* key,
                           const std::string& data_dir) {
#if defined(SDL_PLATFORM_IOS)
    auto folder = cfg.get(section, key);
    if (!folder || folder->empty()) return false;

    std::string path = restored_path(*folder, data_dir);
    if (path == *folder) return false;

    cfg.set(section, key, path);
    return true;
#else
    (void)cfg, (void)section, (void)key, (void)data_dir;
    return false;
#endif
}

} // namespace gt3r::platform
