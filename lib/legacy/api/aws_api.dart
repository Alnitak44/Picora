import 'dart:convert';

import 'package:path/path.dart' as my_path;

import 'package:picora/app/s3_storage.dart';
import 'package:picora/legacy/utils/common_functions.dart';

class AwsImageUploadUtils {
  static final _client = S3StorageClient();

  //上传接口
  static Future<List<String>> uploadApi({
    required String path,
    required String name,
    required Map configMap,
  }) async {
    final config = Map<String, dynamic>.from(configMap);
    final objectPath = S3StorageClient.objectPath(config, name);
    final target = S3StorageClient.target(
      config: config,
      objectPath: objectPath,
    );
    final extension = my_path.extension(path);
    final contentType = getContentType(
      extension.startsWith('.') ? extension.substring(1) : extension,
    );
    late final S3UploadResult uploaded;
    try {
      uploaded = await _client.putFile(
        config: config,
        path: path,
        objectPath: objectPath,
        contentType: contentType,
      );
    } on S3StorageFailure {
      rethrow;
    } catch (error) {
      flogErr(
        error,
        {'path': path, 'name': name},
        'AwsImageUploadUtils',
        'uploadApi',
      );
      throw S3StorageFailure(
        'S3 上传失败：请求未完成（${error.runtimeType}）',
        diagnosticDetails: {
          ...target.diagnosticDetails,
          'operation': 'upload',
          'errorType': error.runtimeType.toString(),
        },
      );
    }
    final customUrl = S3StorageClient.normalizeCustomUrl(config['customUrl']);
    final returnUrl = customUrl == null
        ? uploaded.url
        : S3StorageClient.publicUrl(customUrl, objectPath);
    final formatedURL = getFormatedUrl(returnUrl, name);
    final pictureKey = jsonEncode(Map.from(configMap));
    return ['success', formatedURL, returnUrl, pictureKey, returnUrl];
  }

  static Future<List<String>> deleteApi({
    required Map deleteMap,
    required Map configMap,
  }) async {
    try {
      final stored = jsonDecode(deleteMap['pictureKey'].toString());
      if (stored is! Map) {
        throw const S3StorageFailure('S3 删除失败：上传记录缺少有效的存储配置');
      }
      final config = Map<String, dynamic>.from(stored);
      final fileName = deleteMap['name']?.toString() ?? '';
      final objectPath = S3StorageClient.objectPath(config, fileName);
      final target = S3StorageClient.target(
        config: config,
        objectPath: objectPath,
      );
      try {
        await _client.deleteObject(config: config, objectPath: objectPath);
        return ['success'];
      } on S3StorageFailure {
        rethrow;
      } catch (error) {
        flogErr(error, {'name': fileName}, 'AwsImageUploadUtils', 'deleteApi');
        throw S3StorageFailure(
          'S3 删除失败：请求未完成（${error.runtimeType}）',
          diagnosticDetails: {
            ...target.diagnosticDetails,
            'operation': 'delete',
            'errorType': error.runtimeType.toString(),
          },
        );
      }
    } on S3StorageFailure {
      rethrow;
    } catch (error) {
      flogErr(error, {}, 'AwsImageUploadUtils', 'deleteApi');
      throw const S3StorageFailure('S3 删除失败：上传记录缺少有效的存储配置');
    }
  }
}
