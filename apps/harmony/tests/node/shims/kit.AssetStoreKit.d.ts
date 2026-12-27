export namespace asset {
  type Value = boolean | number | Uint8Array;
  type AssetMap = Map<Tag, Value>;
  enum Tag { SECRET = 0x50000001, ALIAS = 0x50000002, ACCESSIBILITY = 0x20000003, RETURN_TYPE = 0x20000010 }
  enum Accessibility { DEVICE_POWERED_ON = 0, DEVICE_FIRST_UNLOCKED = 1, DEVICE_UNLOCKED = 2 }
  enum ReturnType { ALL = 0, ATTRIBUTES = 1 }
  function add(attributes: AssetMap): Promise<void>;
  function query(query: AssetMap): Promise<Array<AssetMap>>;
  function update(query: AssetMap, attributesToUpdate: AssetMap): Promise<void>;
  function remove(query: AssetMap): Promise<void>;
}
