package service

import jsonv2 "encoding/json/v2"

func jsonUnmarshal(data []byte, v any) error { return jsonv2.Unmarshal(data, v) }
