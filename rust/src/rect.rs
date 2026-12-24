#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct IRect {
    pub left: i32,
    pub top: i32,
    pub right: i32,
    pub bottom: i32,
}

impl IRect {
    #[inline(always)]
    pub const fn empty() -> Self {
        Self {
            left: 0,
            top: 0,
            right: 0,
            bottom: 0,
        }
    }

    #[inline(always)]
    pub const fn from_ltrb(left: i32, top: i32, right: i32, bottom: i32) -> Self {
        Self {
            left,
            top,
            right,
            bottom,
        }
    }

    #[inline(always)]
    pub const fn from_xywh(x: i32, y: i32, width: i32, height: i32) -> Self {
        Self {
            left: x,
            top: y,
            right: x.saturating_add(width),
            bottom: y.saturating_add(height),
        }
    }

    #[inline(always)]
    pub const fn from_wh(width: i32, height: i32) -> Self {
        Self {
            left: 0,
            top: 0,
            right: width,
            bottom: height,
        }
    }

    #[inline(always)]
    pub const fn is_empty(self) -> bool {
        !(self.left < self.right && self.top < self.bottom)
    }

    #[inline(always)]
    pub const fn width(self) -> i32 {
        self.right.saturating_sub(self.left)
    }

    #[inline(always)]
    pub const fn height(self) -> i32 {
        self.bottom.saturating_sub(self.top)
    }

    #[inline(always)]
    pub const fn contains(self, other: IRect) -> bool {
        !self.is_empty()
            && (other.is_empty()
                || (other.left >= self.left
                    && other.top >= self.top
                    && other.right <= self.right
                    && other.bottom <= self.bottom))
    }

    #[inline(always)]
    pub fn union(self, other: IRect) -> IRect {
        if self.is_empty() {
            return other;
        }
        if other.is_empty() {
            return self;
        }
        IRect {
            left: self.left.min(other.left),
            top: self.top.min(other.top),
            right: self.right.max(other.right),
            bottom: self.bottom.max(other.bottom),
        }
    }

    #[inline(always)]
    pub const fn intersects_with_rect(self, other: IRect) -> bool {
        !self.is_empty()
            && !other.is_empty()
            && self.left < other.right
            && self.top < other.bottom
            && self.right > other.left
            && self.bottom > other.top
    }

    #[inline(always)]
    pub fn intersection(self, other: IRect) -> Option<IRect> {
        if self.intersects_with_rect(other) {
            Some(IRect {
                left: self.left.max(other.left),
                top: self.top.max(other.top),
                right: self.right.min(other.right),
                bottom: self.bottom.min(other.bottom),
            })
        } else {
            None
        }
    }
}

#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Span {
    pub left: i32,
    pub right: i32,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct SpanLine {
    pub top: i32,
    pub bottom: i32,
    pub span_end: u32,
}

#[derive(Clone, Copy, Debug, Default)]
pub(crate) struct ActiveRect {
    pub left: i32,
    pub right: i32,
    pub bottom: i32,
}
