#include "include/flutter_secure_storage_linux/flutter_secure_storage_linux_plugin.h"
#include "include/Secret.hpp"
#include "include/json.hpp"

#include <cstring>
#include <exception>
#include <stdexcept>
#include <string>

#include <flutter_linux/flutter_linux.h>
#include <gtk/gtk.h>
#include <libsecret/secret.h>

#define flutter_secure_storage_linux_plugin(obj)                     \
  (G_TYPE_CHECK_INSTANCE_CAST((obj), flutter_secure_storage_linux_plugin_get_type(), \
                              FlutterSecureStorageLinuxPlugin))

struct _FlutterSecureStorageLinuxPlugin {
  GObject parent_instance;
};

G_DEFINE_TYPE(FlutterSecureStorageLinuxPlugin, flutter_secure_storage_linux_plugin,
              g_object_get_type())

// ---------------------------------------------------------------------------
// SelfMusic fork: libsecret 调用全部下沉到后台工作线程。
//
// 上游 1.2.3 在 GTK 平台线程里同步调用 secret_password_*_sync，并每次读取前
// 写一条 warmup dummy 项。GNOME Keyring 未解锁 / 没有登录 keyring 时，libsecret
// 会拉起 gcr-prompter 等待密码，同步调用把整个平台线程卡死：Flutter 窗口无法
// 绘制、输入无响应，已经发起的 path_provider / 窗口管理调用也全部堵住。
//
// 这里只把「libsecret 同步 I/O」移出平台线程；FlValue 构建与
// fl_method_call_respond 仍通过 g_idle_add 回到平台线程执行。Dart 侧再做超时
// 与降级，因此系统 keyring 异常时应用仍能启动，只损失需要凭据的远端功能。
// ---------------------------------------------------------------------------

namespace {

SecretStorage keyring;
GMutex keyring_mutex;

enum class Op {
  kWrite,
  kRead,
  kReadAll,
  kDelete,
  kDeleteAll,
  kContainsKey,
};

struct WorkerTask {
  FlMethodCall* method_call;
  Op op;
  gchar* key;
  gchar* value;
};

struct WorkerResult {
  FlMethodCall* method_call;
  Op op;
  gboolean ok;
  gchar* error;
  gchar* string_value;
  gboolean bool_value;
  GHashTable* map_value;
};

gchar* CopyStringValue(FlValue* map, const gchar* name) {
  FlValue* value = fl_value_lookup_string(map, name);
  if (value == nullptr || fl_value_get_type(value) != FL_VALUE_TYPE_STRING) {
    return nullptr;
  }
  const gchar* raw = fl_value_get_string(value);
  if (raw == nullptr) return nullptr;
  return g_strdup(raw);
}

void RespondBaseError(FlMethodCall* method_call,
                      const gchar* message,
                      const gchar* details = nullptr) {
  fl_method_call_respond_error(method_call, "Libsecret error", message, nullptr,
                               nullptr);
  (void)details;
}

gboolean RespondOnMainThread(gpointer data) {
  auto* result = static_cast<WorkerResult*>(data);
  if (!result->ok) {
    g_warning("libsecret_error: %s",
              result->error != nullptr ? result->error : "unknown error");
    fl_method_call_respond_error(result->method_call, "Libsecret error",
                                 result->error != nullptr ? result->error
                                                          : "unknown error",
                                 nullptr, nullptr);
  } else {
    switch (result->op) {
      case Op::kRead: {
        g_autoptr(FlValue) value = nullptr;
        if (result->string_value != nullptr) {
          value = fl_value_new_string(result->string_value);
        }
        fl_method_call_respond_success(result->method_call, value, nullptr);
        break;
      }
      case Op::kReadAll: {
        g_autoptr(FlValue) value = fl_value_new_map();
        if (result->map_value != nullptr) {
          GHashTableIter iter;
          gpointer key = nullptr;
          gpointer val = nullptr;
          g_hash_table_iter_init(&iter, result->map_value);
          while (g_hash_table_iter_next(&iter, &key, &val)) {
            fl_value_set_string_take(
                value, static_cast<const gchar*>(key),
                fl_value_new_string(static_cast<const gchar*>(val)));
          }
        }
        fl_method_call_respond_success(result->method_call, value, nullptr);
        break;
      }
      case Op::kContainsKey: {
        g_autoptr(FlValue) value =
            fl_value_new_bool(result->bool_value ? TRUE : FALSE);
        fl_method_call_respond_success(result->method_call, value, nullptr);
        break;
      }
      case Op::kWrite:
      case Op::kDelete:
      case Op::kDeleteAll:
        fl_method_call_respond_success(result->method_call, nullptr, nullptr);
        break;
    }
  }

  g_clear_object(&result->method_call);
  g_free(result->error);
  g_free(result->string_value);
  if (result->map_value != nullptr) {
    g_hash_table_unref(result->map_value);
  }
  g_free(result);
  return G_SOURCE_REMOVE;
}

gpointer WorkerMain(gpointer data) {
  auto* task = static_cast<WorkerTask*>(data);
  auto* result = g_new0(WorkerResult, 1);
  result->method_call = task->method_call;
  result->op = task->op;

  // libsecret / GDBus 同步调用在后台线程也需要一个线程默认的 GMainContext。
  GMainContext* context = g_main_context_new();
  g_main_context_push_thread_default(context);

  g_mutex_lock(&keyring_mutex);
  try {
    switch (task->op) {
      case Op::kWrite:
        keyring.addItem(task->key, task->value);
        break;
      case Op::kRead: {
        const std::string value = keyring.getItem(task->key);
        if (!value.empty()) result->string_value = g_strdup(value.c_str());
        break;
      }
      case Op::kReadAll: {
        nlohmann::json data = keyring.readFromKeyring();
        result->map_value =
            g_hash_table_new_full(g_str_hash, g_str_equal, g_free, g_free);
        if (data.is_object()) {
          for (auto it = data.begin(); it != data.end(); ++it) {
            if (!it.value().is_string()) continue;
            const std::string value = it.value().get<std::string>();
            g_hash_table_insert(result->map_value,
                                g_strdup(it.key().c_str()),
                                g_strdup(value.c_str()));
          }
        }
        break;
      }
      case Op::kDelete:
        keyring.deleteItem(task->key);
        break;
      case Op::kDeleteAll:
        keyring.deleteKeyring();
        break;
      case Op::kContainsKey: {
        nlohmann::json data = keyring.readFromKeyring();
        result->bool_value =
            (data.is_object() && data.contains(task->key)) ? TRUE : FALSE;
        break;
      }
    }
    result->ok = TRUE;
  } catch (const std::exception& e) {
    result->ok = FALSE;
    result->error = g_strdup(e.what());
  } catch (const gchar* e) {
    result->ok = FALSE;
    result->error = g_strdup(e != nullptr ? e : "libsecret error");
  } catch (...) {
    result->ok = FALSE;
    result->error = g_strdup("unknown libsecret error");
  }
  g_mutex_unlock(&keyring_mutex);

  g_main_context_pop_thread_default(context);
  g_main_context_unref(context);

  g_free(task->key);
  g_free(task->value);
  g_free(task);

  g_idle_add(RespondOnMainThread, result);
  return nullptr;
}

void EnqueueTask(FlMethodCall* method_call,
                 Op op,
                 gchar* key,
                 gchar* value) {
  auto* task = g_new0(WorkerTask, 1);
  // 平台线程交出所有权，工作线程完成后再回到主线程 respond。
  task->method_call = FL_METHOD_CALL(g_object_ref(method_call));
  task->op = op;
  task->key = key;
  task->value = value;
  GThread* thread = g_thread_new("secure-storage", WorkerMain, task);
  g_thread_unref(thread);
}

}  // namespace

static void flutter_secure_storage_linux_plugin_handle_method_call(
    FlutterSecureStorageLinuxPlugin* self,
    FlMethodCall* method_call) {
  (void)self;
  const gchar* method = fl_method_call_get_name(method_call);
  FlValue* args = fl_method_call_get_args(method_call);
  if (method == nullptr || args == nullptr ||
      fl_value_get_type(args) != FL_VALUE_TYPE_MAP) {
    RespondBaseError(method_call,
                     "args given to function is not a map");
    return;
  }

  if (strcmp(method, "readAll") == 0) {
    EnqueueTask(method_call, Op::kReadAll, nullptr, nullptr);
    return;
  }
  if (strcmp(method, "deleteAll") == 0) {
    EnqueueTask(method_call, Op::kDeleteAll, nullptr, nullptr);
    return;
  }

  gchar* key = CopyStringValue(args, "key");
  if (strcmp(method, "write") == 0) {
    gchar* value = CopyStringValue(args, "value");
    if (key == nullptr || value == nullptr) {
      g_free(key);
      g_free(value);
      RespondBaseError(method_call, "Key or Value was null");
      return;
    }
    EnqueueTask(method_call, Op::kWrite, key, value);
    return;
  }
  if (strcmp(method, "read") == 0 ||
      strcmp(method, "delete") == 0 ||
      strcmp(method, "containsKey") == 0) {
    if (key == nullptr) {
      RespondBaseError(method_call, "Key is null");
      return;
    }
    Op op = Op::kRead;
    if (strcmp(method, "delete") == 0) {
      op = Op::kDelete;
    } else if (strcmp(method, "containsKey") == 0) {
      op = Op::kContainsKey;
    }
    EnqueueTask(method_call, op, key, nullptr);
    return;
  }

  g_free(key);
  fl_method_call_respond_not_implemented(method_call, nullptr);
}

static void flutter_secure_storage_linux_plugin_dispose(GObject* object) {
  G_OBJECT_CLASS(flutter_secure_storage_linux_plugin_parent_class)
      ->dispose(object);
}

static void flutter_secure_storage_linux_plugin_class_init(
    FlutterSecureStorageLinuxPluginClass* klass) {
  G_OBJECT_CLASS(klass)->dispose = flutter_secure_storage_linux_plugin_dispose;
}

static void flutter_secure_storage_linux_plugin_init(
    FlutterSecureStorageLinuxPlugin* self) {
  (void)self;
}

static void method_call_cb(FlMethodChannel* channel,
                           FlMethodCall* method_call,
                           gpointer user_data) {
  (void)channel;
  auto* plugin = flutter_secure_storage_linux_plugin(user_data);
  flutter_secure_storage_linux_plugin_handle_method_call(plugin, method_call);
}

void flutter_secure_storage_linux_plugin_register_with_registrar(
    FlPluginRegistrar* registrar) {
  FlutterSecureStorageLinuxPlugin* plugin =
      flutter_secure_storage_linux_plugin(
          g_object_new(flutter_secure_storage_linux_plugin_get_type(),
                       nullptr));

  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  g_autoptr(FlMethodChannel) channel = fl_method_channel_new(
      fl_plugin_registrar_get_messenger(registrar),
      "plugins.it_nomads.com/flutter_secure_storage", FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(
      channel, method_call_cb, g_object_ref(plugin), g_object_unref);
  g_autofree gchar* label =
      g_strdup_printf("%s/FlutterSecureStorage", APPLICATION_ID);
  g_autofree gchar* account =
      g_strdup_printf("%s.secureStorage", APPLICATION_ID);
  keyring.setLabel(label);
  keyring.addAttribute("account", account);
  g_object_unref(plugin);
}
