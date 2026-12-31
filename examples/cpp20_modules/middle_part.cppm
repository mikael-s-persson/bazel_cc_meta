module;

export module middle:part;

import lowest;

export namespace middle {

constexpr int base_value() { return lowest::value() + 1; }

}  // namespace middle
