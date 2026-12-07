import 'package:dio/dio.dart';
import 'package:dio/browser.dart';

// connectTimeout+receiveTimeout becomes the XHR timeout; per-request receive bounds are set in BridgeApi.
Dio createDio() =>
    Dio(BaseOptions(connectTimeout: const Duration(seconds: 15)))
      ..httpClientAdapter = BrowserHttpClientAdapter(withCredentials: true);
