#include "my_application.h"

#include <flutter_linux/flutter_linux.h>
#ifdef GDK_WINDOWING_X11
#include <gdk/gdkx.h>
#endif

#include "flutter/generated_plugin_registrant.h"

#include <fstream>
#include <string>
#include <vector>
#include <cstring>
#include <cerrno>
#include <sys/random.h>
#include <utility>
#include <libsecret/secret.h>

namespace {

// 主密钥保存在 libsecret Secret Service（gnome-keyring/ kwallet 等）中：
// 首次使用 CSPRNG 随机生成 32 字节，之后只从安全存储读取。
// 不再使用 /etc/machine-id + 固定 salt 派生，也绝不回退到源码内常量。
// 属性表以全零项结尾。终止项的 type 必须写枚举值本身：写成整数 0 时
// clang（CI 的 Ubuntu 24.04+ 默认编译器）报 cannot initialize a member
// subobject of type 'SecretSchemaAttributeType' with an rvalue of type 'int'，
// v1.5.11 的 Linux 构建因此失败过。
static const SecretSchema kMasterKeySchema = {
  "com.keiskei.aiterminal.MasterKey", SECRET_SCHEMA_NONE,
  { { "purpose", SECRET_SCHEMA_ATTRIBUTE_STRING }, {} }
};

static bool RandomBytes(uint8_t* out, size_t len) {
  size_t filled = 0;
  while (filled < len) {
    ssize_t n = getrandom(out + filled, len - filled, 0);
    if (n < 0) {
      if (errno == EINTR) continue;
      return false;
    }
    filled += static_cast<size_t>(n);
  }
  return true;
}

static bool GetOrCreateMasterKey(std::vector<uint8_t>* out, std::string* error) {
  GError* err = nullptr;
  gchar* stored = secret_password_lookup_sync(
      &kMasterKeySchema, nullptr, &err,
      "purpose", "database-master-key", nullptr);
  if (err != nullptr) {
    *error = std::string("读取 libsecret 主密钥失败: ") + err->message;
    g_error_free(err);
    return false;
  }
  if (stored != nullptr) {
    gsize decoded_len = 0;
    guchar* decoded = g_base64_decode(stored, &decoded_len);
    g_free(stored);
    if (decoded != nullptr && decoded_len == 32) {
      out->assign(decoded, decoded + decoded_len);
      g_free(decoded);
      return true;
    }
    g_free(decoded);
    *error = "libsecret 中的主密钥长度异常（期望 32 字节）";
    return false;
  }

  std::vector<uint8_t> fresh(32);
  if (!RandomBytes(fresh.data(), fresh.size())) {
    *error = std::string("getrandom 生成主密钥失败: ") + g_strerror(errno);
    return false;
  }
  gchar* encoded = g_base64_encode(fresh.data(), fresh.size());
  gboolean stored_ok = secret_password_store_sync(
      &kMasterKeySchema, SECRET_COLLECTION_DEFAULT,
      "AI Terminal database master key", encoded, nullptr, &err,
      "purpose", "database-master-key", nullptr);
  g_free(encoded);
  if (!stored_ok) {
    *error = std::string("写入 libsecret 主密钥失败: ") +
             (err != nullptr ? err->message : "unknown");
    if (err != nullptr) g_error_free(err);
    return false;
  }
  *out = std::move(fresh);
  return true;
}

// MethodChannel 回调：返回主密钥
// 注意：Flutter Linux SDK 3.x 要求 handler 签名为 (channel, method_call, user_data)
void security_method_call_handler(FlMethodChannel* channel,
                                  FlMethodCall* method_call,
                                  gpointer user_data) {
  const gchar* method = fl_method_call_get_name(method_call);
  if (g_strcmp0(method, "getMasterKey") == 0) {
    std::vector<uint8_t> key;
    std::string error;
    if (GetOrCreateMasterKey(&key, &error)) {
      g_autoptr(FlValue) result = fl_value_new_uint8_list(key.data(), key.size());
      fl_method_call_respond_success(method_call, result, nullptr);
    } else {
      g_autoptr(FlValue) details = fl_value_new_string(error.c_str());
      fl_method_call_respond_error(method_call, "KEY_ERROR", error.c_str(),
                                   details, nullptr);
    }
  } else {
    fl_method_call_respond_not_implemented(method_call, nullptr);
  }
}

}  // namespace

struct _MyApplication {
  GtkApplication parent_instance;
  char** dart_entrypoint_arguments;
};

G_DEFINE_TYPE(MyApplication, my_application, GTK_TYPE_APPLICATION)

// Called when first Flutter frame received.
static void first_frame_cb(MyApplication* self, FlView* view) {
  gtk_widget_show(gtk_widget_get_toplevel(GTK_WIDGET(view)));
}

// Implements GApplication::activate.
static void my_application_activate(GApplication* application) {
  MyApplication* self = MY_APPLICATION(application);
  GtkWindow* window =
      GTK_WINDOW(gtk_application_window_new(GTK_APPLICATION(application)));

  // Use a header bar when running in GNOME as this is the common style used
  // by applications and is the setup most users will be using (e.g. Ubuntu
  // desktop).
  // If running on X and not using GNOME then just use a traditional title bar
  // in case the window manager does more exotic layout, e.g. tiling.
  // If running on Wayland assume the header bar will work (may need changing
  // if future cases occur).
  gboolean use_header_bar = TRUE;
#ifdef GDK_WINDOWING_X11
  GdkScreen* screen = gtk_window_get_screen(window);
  if (GDK_IS_X11_SCREEN(screen)) {
    const gchar* wm_name = gdk_x11_screen_get_window_manager_name(screen);
    if (g_strcmp0(wm_name, "GNOME Shell") != 0) {
      use_header_bar = FALSE;
    }
  }
#endif
  if (use_header_bar) {
    GtkHeaderBar* header_bar = GTK_HEADER_BAR(gtk_header_bar_new());
    gtk_widget_show(GTK_WIDGET(header_bar));
    gtk_header_bar_set_title(header_bar, "ai_terminal");
    gtk_header_bar_set_show_close_button(header_bar, TRUE);
    gtk_window_set_titlebar(window, GTK_WIDGET(header_bar));
  } else {
    gtk_window_set_title(window, "ai_terminal");
  }

  gtk_window_set_default_size(window, 1280, 720);

  g_autoptr(FlDartProject) project = fl_dart_project_new();
  fl_dart_project_set_dart_entrypoint_arguments(
      project, self->dart_entrypoint_arguments);

  FlView* view = fl_view_new(project);
  GdkRGBA background_color;
  // Background defaults to black, override it here if necessary, e.g. #00000000
  // for transparent.
  gdk_rgba_parse(&background_color, "#000000");
  fl_view_set_background_color(view, &background_color);
  gtk_widget_show(GTK_WIDGET(view));
  gtk_container_add(GTK_CONTAINER(window), GTK_WIDGET(view));

  // Show the window when Flutter renders.
  // Requires the view to be realized so we can start rendering.
  g_signal_connect_swapped(view, "first-frame", G_CALLBACK(first_frame_cb),
                           self);
  gtk_widget_realize(GTK_WIDGET(view));

  fl_register_plugins(FL_PLUGIN_REGISTRY(view));

  // 注册安全插件（libsecret 主密钥）
  {
    FlBinaryMessenger* messenger = fl_engine_get_binary_messenger(
        fl_view_get_engine(view));
    g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
    g_autoptr(FlMethodChannel) channel = fl_method_channel_new(
        messenger, "com.keiskei.aiterminal/security",
        FL_METHOD_CODEC(codec));
    fl_method_channel_set_method_call_handler(
        channel, security_method_call_handler, nullptr, nullptr);
  }

  gtk_widget_grab_focus(GTK_WIDGET(view));
}

// Implements GApplication::local_command_line.
static gboolean my_application_local_command_line(GApplication* application,
                                                  gchar*** arguments,
                                                  int* exit_status) {
  MyApplication* self = MY_APPLICATION(application);
  // Strip out the first argument as it is the binary name.
  self->dart_entrypoint_arguments = g_strdupv(*arguments + 1);

  g_autoptr(GError) error = nullptr;
  if (!g_application_register(application, nullptr, &error)) {
    g_warning("Failed to register: %s", error->message);
    *exit_status = 1;
    return TRUE;
  }

  g_application_activate(application);
  *exit_status = 0;

  return TRUE;
}

// Implements GApplication::startup.
static void my_application_startup(GApplication* application) {
  // MyApplication* self = MY_APPLICATION(object);

  // Perform any actions required at application startup.

  G_APPLICATION_CLASS(my_application_parent_class)->startup(application);
}

// Implements GApplication::shutdown.
static void my_application_shutdown(GApplication* application) {
  // MyApplication* self = MY_APPLICATION(object);

  // Perform any actions required at application shutdown.

  G_APPLICATION_CLASS(my_application_parent_class)->shutdown(application);
}

// Implements GObject::dispose.
static void my_application_dispose(GObject* object) {
  MyApplication* self = MY_APPLICATION(object);
  g_clear_pointer(&self->dart_entrypoint_arguments, g_strfreev);
  G_OBJECT_CLASS(my_application_parent_class)->dispose(object);
}

static void my_application_class_init(MyApplicationClass* klass) {
  G_APPLICATION_CLASS(klass)->activate = my_application_activate;
  G_APPLICATION_CLASS(klass)->local_command_line =
      my_application_local_command_line;
  G_APPLICATION_CLASS(klass)->startup = my_application_startup;
  G_APPLICATION_CLASS(klass)->shutdown = my_application_shutdown;
  G_OBJECT_CLASS(klass)->dispose = my_application_dispose;
}

static void my_application_init(MyApplication* self) {}

MyApplication* my_application_new() {
  // Set the program name to the application ID, which helps various systems
  // like GTK and desktop environments map this running application to its
  // corresponding .desktop file. This ensures better integration by allowing
  // the application to be recognized beyond its binary name.
  g_set_prgname(APPLICATION_ID);

  return MY_APPLICATION(g_object_new(my_application_get_type(),
                                     "application-id", APPLICATION_ID, "flags",
                                     G_APPLICATION_NON_UNIQUE, nullptr));
}
