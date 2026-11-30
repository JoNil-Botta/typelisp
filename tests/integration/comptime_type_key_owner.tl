(defstruct View
  (:lifetimes source)
  (value (& source i64)))