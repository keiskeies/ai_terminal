#include "security_util.h"

#include <windows.h>
#include <wincrypt.h>
#include <bcrypt.h>
#include <shlobj.h>
#include <string>
#include <fstream>
#include <filesystem>

#pragma comment(lib, "Crypt32.lib")
#pragma comment(lib, "bcrypt.lib")

namespace {

// 获取密钥文件路径：%APPDATA%/ai_terminal/masterkey.bin
bool GetKeyFilePath(std::wstring* out, std::string* error) {
  PWSTR app_data_path = nullptr;
  HRESULT hr = SHGetKnownFolderPath(FOLDERID_RoamingAppData, 0, nullptr,
                                    &app_data_path);
  if (FAILED(hr) || app_data_path == nullptr) {
    if (error) *error = "SHGetKnownFolderPath failed: " + std::to_string(hr);
    if (app_data_path) CoTaskMemFree(app_data_path);
    return false;
  }
  std::wstring path(app_data_path);
  CoTaskMemFree(app_data_path);
  path += L"\\ai_terminal";
  if (!CreateDirectoryW(path.c_str(), nullptr)) {
    DWORD err = GetLastError();
    if (err != ERROR_ALREADY_EXISTS) {
      if (error) {
        *error = "CreateDirectoryW failed: " + std::to_string(err);
      }
      return false;
    }
  }
  path += L"\\masterkey.bin";
  *out = path;
  return true;
}

// DPAPI 加密。失败返回空并设置 error。
std::vector<uint8_t> ProtectData(const uint8_t* data, size_t len,
                                 std::string* error) {
  DATA_BLOB input;
  input.cbData = static_cast<DWORD>(len);
  input.pbData = const_cast<BYTE*>(data);
  DATA_BLOB output;

  if (CryptProtectData(&input, L"MasterKey", nullptr, nullptr, nullptr,
                       CRYPTPROTECT_UI_FORBIDDEN, &output)) {
    std::vector<uint8_t> result(output.pbData, output.pbData + output.cbData);
    LocalFree(output.pbData);
    return result;
  }
  if (error) *error = "CryptProtectData failed: " + std::to_string(GetLastError());
  return {};
}

// DPAPI 解密。失败返回空并设置 error。
std::vector<uint8_t> UnprotectData(const uint8_t* data, size_t len,
                                   std::string* error) {
  DATA_BLOB input;
  input.cbData = static_cast<DWORD>(len);
  input.pbData = const_cast<BYTE*>(data);
  DATA_BLOB output;

  if (CryptUnprotectData(&input, nullptr, nullptr, nullptr, nullptr,
                         CRYPTPROTECT_UI_FORBIDDEN, &output)) {
    std::vector<uint8_t> result(output.pbData, output.pbData + output.cbData);
    LocalFree(output.pbData);
    return result;
  }
  if (error) {
    *error = "CryptUnprotectData failed: " + std::to_string(GetLastError());
  }
  return {};
}

// 生成 32 字节密码学随机密钥；失败返回 false。
bool GenerateRandomKey(std::vector<uint8_t>* out, std::string* error) {
  out->assign(32, 0);
  NTSTATUS status = BCryptGenRandom(nullptr, out->data(),
                                    static_cast<ULONG>(out->size()),
                                    BCRYPT_USE_SYSTEM_PREFERRED_RNG);
  if (!BCRYPT_SUCCESS(status)) {
    if (error) *error = "BCryptGenRandom failed: " + std::to_string(status);
    out->assign(32, 0);
    return false;
  }
  return true;
}

}  // namespace

bool GetOrCreateMasterKey(std::vector<uint8_t>* out, std::string* error) {
  if (out == nullptr) return false;
  out->clear();
  if (error) error->clear();

  std::wstring key_path;
  if (!GetKeyFilePath(&key_path, error)) return false;

  // 1. 尝试读取已存在的密钥文件
  std::ifstream file(std::filesystem::path(key_path), std::ios::binary);
  if (file) {
    std::vector<uint8_t> encrypted(
        (std::istreambuf_iterator<char>(file)),
        std::istreambuf_iterator<char>());
    file.close();

    if (encrypted.empty()) {
      if (error) *error = "master key file is empty";
      return false;
    }
    std::string decrypt_error;
    auto decrypted = UnprotectData(encrypted.data(), encrypted.size(),
                                   &decrypt_error);
    if (decrypted.size() != 32) {
      if (error) {
        *error = "master key file cannot be decrypted with current user "
                 "DPAPI: " + decrypt_error;
      }
      return false;
    }
    *out = std::move(decrypted);
    return true;
  }

  // 2. 生成新密钥（CSPRNG；失败必须抛错，绝不回退到时间戳/rand）
  if (!GenerateRandomKey(out, error)) return false;

  // 3. DPAPI 加密后原子写入文件
  std::string protect_error;
  auto protected_key = ProtectData(out->data(), out->size(), &protect_error);
  if (protected_key.empty()) {
    if (error) *error = protect_error;
    out->assign(32, 0);
    out->clear();
    return false;
  }

  std::wstring temp_path = key_path + L".tmp";
  {
    std::ofstream temp_file(std::filesystem::path(temp_path),
                            std::ios::binary | std::ios::trunc);
    if (!temp_file) {
      if (error) *error = "cannot open temp master key file for writing";
      out->assign(32, 0);
      out->clear();
      return false;
    }
    temp_file.write(reinterpret_cast<const char*>(protected_key.data()),
                    protected_key.size());
    temp_file.flush();
    if (!temp_file.good()) {
      if (error) *error = "failed to write temp master key file";
      out->assign(32, 0);
      out->clear();
      return false;
    }
  }
  if (!MoveFileExW(temp_path.c_str(), key_path.c_str(),
                   MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH)) {
    if (error) {
      *error = "MoveFileExW failed: " + std::to_string(GetLastError());
    }
    DeleteFileW(temp_path.c_str());
    out->assign(32, 0);
    out->clear();
    return false;
  }
  return true;
}
