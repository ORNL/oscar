package imager

import "encoding/json"

func jsonMarshalBytes(v any) ([]byte, error) {
	return json.Marshal(v)
}
